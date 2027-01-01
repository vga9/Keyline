import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension HIDOpenFailure {
    var messageKey: String {
        switch self {
        case .notPrivileged: return "HID 接管失败：系统不允许独占键盘类遥控器"
        case .notPermitted: return "输入监控未生效，请在系统设置重新添加并允许 Keyline.app"
        case .exclusiveAccess: return "遥控器 HID 已被占用，请关闭其他 Keyline 或占用程序后重试"
        case .helperUnavailable: return "按键助手需要修复"
        case .helperApprovalRequired: return "请在输入监控中允许按键助手"
        case .helperNotInstalled: return "需要安装按键助手"
        case .helperNeedsReinstall: return "按键助手需要修复"
        case .helperNeedsUpdate: return "按键助手需要更新"
        case .other: return "HID 接管失败"
        }
    }

    var localizedMessage: String {
        let base = L10n.key(messageKey)
        if case .other(let code) = self {
            return "\(base) (0x\(String(format: "%08X", UInt32(bitPattern: code))))"
        }
        return base
    }
}


extension HIDHelperAdminFeedback {
    var messageKey: String {
        switch self {
        case .failed(let operation, _): return operation.failureMessageKey
        }
    }

    var operation: HIDHelperAdminOperation? {
        switch self {
        case .failed(let operation, _): return operation
        }
    }
}

extension HIDHelperAdminOperation {
    var failureMessageKey: String {
        switch self {
        case .install: "安装失败"
        case .uninstall: "卸载未完成"
        case .repair: "修复失败"
        case .update: "更新失败"
        }
    }
}

extension KeyboardCaptureStatus {
    func badgeMessageKey(connected: Bool) -> String? {
        if !connected, self == .waitingForHID { return nil }
        return messageKey
    }

    var messageKey: String? {
        switch self {
        case .permissionsMissing(.both): return "缺少辅助功能、输入监控权限"
        case .permissionsMissing(.accessibility): return "缺少辅助功能权限"
        case .permissionsMissing(.inputMonitoring): return "缺少输入监控权限"
        case .waitingForHID: return "等待 HID 接管"
        case .hidOpenFailed(let failure): return failure.messageKey
        case .ready: return nil
        }
    }

    var localizedMessage: String? {
        if case .hidOpenFailed(let failure) = self { return failure.localizedMessage }
        return messageKey.map(L10n.key)
    }

    func badgeLocalizedMessage(connected: Bool) -> String? {
        guard badgeMessageKey(connected: connected) != nil else { return nil }
        return localizedMessage
    }
}

enum RemoteCardAction: Equatable {
    case bluetoothSettings, privacy

    var titleKey: String {
        switch self {
        case .bluetoothSettings: "蓝牙设置…"
        case .privacy: "权限与隐私"
        }
    }
}

/// Shared device-page card and chooser badge presentation. Core setup issues
/// always win; connection/pairing hints only appear when the core can capture.
struct RemoteConnectionPresentation: Equatable {
    let connected: Bool
    let statusKey: String
    let issueKey: String?
    let issueSuffix: String?
    let pairingHintKey: String?
    let action: RemoteCardAction

    var localizedIssue: String? {
        guard let issueKey else { return nil }
        return L10n.key(issueKey) + (issueSuffix ?? "")
    }

    static func resolve(capture: KeyboardCaptureStatus,
                        helper: HelperFooterIssue?,
                        bluetoothGranted: Bool,
                        connected: Bool,
                        bluetoothRadio: BluetoothRadioState,
                        hasSeenRemote: Bool) -> Self {
        let statusKey = connected ? "遥控器已连接" : "未连接"
        if let core = WorkspaceFooterState.coreIssue(capture: capture, helper: helper) {
            var suffix: String?
            if case .captureFailed(.other(let code)) = core {
                suffix = " (0x\(String(format: "%08X", UInt32(bitPattern: code))))"
            }
            return Self(connected: connected, statusKey: statusKey,
                        issueKey: core.title, issueSuffix: suffix,
                        pairingHintKey: nil, action: .privacy)
        }
        if !bluetoothGranted {
            return Self(connected: connected, statusKey: statusKey,
                        issueKey: nil, issueSuffix: nil,
                        pairingHintKey: nil, action: .privacy)
        }
        if connected {
            if capture == .waitingForHID {
                return Self(connected: true, statusKey: statusKey,
                            issueKey: "等待按键接管", issueSuffix: nil,
                            pairingHintKey: nil, action: .privacy)
            }
            return Self(connected: true, statusKey: statusKey,
                        issueKey: nil, issueSuffix: nil,
                        pairingHintKey: nil, action: .bluetoothSettings)
        }
        switch bluetoothRadio {
        case .poweredOff:
            return Self(connected: false, statusKey: statusKey,
                        issueKey: "蓝牙已关闭", issueSuffix: nil,
                        pairingHintKey: nil, action: .bluetoothSettings)
        case .unsupported:
            return Self(connected: false, statusKey: statusKey,
                        issueKey: "蓝牙不可用", issueSuffix: nil,
                        pairingHintKey: nil, action: .bluetoothSettings)
        case .unknown, .poweredOn:
            return Self(connected: false, statusKey: statusKey,
                        issueKey: nil, issueSuffix: nil,
                        pairingHintKey: hasSeenRemote ? nil : "请确认遥控器已开机，并在蓝牙设置中完成配对",
                        action: .bluetoothSettings)
        }
    }
}

/// Transport availability is independent from permission to intercept keys.
@MainActor
struct RemoteConnectionBadge: View {
    let remote: SupportedRemoteID
    @ObservedObject var console: ConsoleViewModel
    var body: some View {
        let presentation = console.remoteConnectionPresentation(for: remote)
        let detail = presentation.localizedIssue
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Circle().fill(presentation.connected ? Color.green : Color.secondary.opacity(0.5))
                    .frame(width: 6, height: 6)
                Text(L10n.key(presentation.statusKey))
            }
            if let detail {
                Text(detail).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            if let hint = presentation.pairingHintKey {
                Text(L10n.key(hint)).fixedSize(horizontal: false, vertical: true)
            }
        }.font(.caption).foregroundStyle(.secondary)
            .accessibilityElement(children: .combine)
            .help(detail ?? presentation.pairingHintKey.map(L10n.key)
                  ?? L10n.key(presentation.connected ? "遥控器已连接，按键已接管" : "等待遥控器连接"))
    }
}

@MainActor
struct RemoteDeviceChooser: View {
    @Binding var remote: SupportedRemoteID
    @ObservedObject var console: ConsoleViewModel
    var onClose: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(L10n.key("选择遥控器")).font(.title2.weight(.semibold))
                Spacer()
                WorkspaceCloseButton(action: onClose)
            }
            ForEach(SupportedRemoteID.allCases) { item in
                Button { remote = item; onClose() } label: {
                    HStack(spacing: 16) {
                        RemoteArtworkView(remote: item).frame(width: 32, height: 96)
                        VStack(alignment: .leading, spacing: 7) {
                            Text(L10n.key("Google Chromecast Voice Remote")).fontWeight(.medium)
                            Text(L10n.key(item == .chromecast ? "G9N9N · 蓝牙连接" : "USB 接收器连接")).dialogHelp()
                            RemoteConnectionBadge(remote: item, console: console)
                        }
                        Spacer()
                        if remote == item { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
                    }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
                        .background(remote == item ? Color.accentColor.opacity(0.07) : Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 9))
                        .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(remote == item ? Color.accentColor : Color.primary.opacity(0.12)) }
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityAddTraits(remote == item ? [.isSelected] : [])
            }
        }.padding(27).frame(width: 430)
    }
}

enum SchemeManagementPage: String, CaseIterable {
    case profiles = "全部方案", create = "新建方案", importArchive = "导入方案"
    static let panelWidth: CGFloat = 620
    static let panelHeight: CGFloat = 610
}

/// Compact management surface: explicit add/import/delete, no automatic removal.
@MainActor
struct SchemeManagementDialog: View {
    @ObservedObject var store: RemoteSchemeStore
    let installed: InstalledApplicationCatalog
    var onClose: () -> Void
    @Binding var page: SchemeManagementPage
    @Binding var renameSession: SchemeRenameSession?
    var onCreate: (UUID) -> Void
    var onImport: (RemoteSchemeStore.ImportImpact, Int?) -> Void
    var onImportFailure: (String) -> Void = { _ in }
    var onSelect: (UUID) -> Void
    var onDelete: (RemoteScheme) -> Void
    var saveName: (UUID, String) -> Bool = { _, _ in true }
    var onRenameFinished: () -> Void = {}
    var renameError: String? = nil
    var feedback: AnyView? = nil
    @State private var query = ""
    @FocusState private var searchFocused: Bool
    @FocusState private var focusedProfileMenu: UUID?
    private var schemes: [RemoteScheme] {
        store.schemes.filter { query.isEmpty || $0.displayName.localizedCaseInsensitiveContains(query) }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(L10n.key("方案管理")).font(.title2.weight(.semibold))
                Text("\(store.schemes.count)").foregroundStyle(.tertiary)
                Spacer()
                WorkspaceCloseButton(action: onClose)
            }
            if store.loadError == nil {
                Picker(L10n.key("方案管理"), selection: $page) {
                    ForEach(SchemeManagementPage.allCases, id: \.self) { Text(L10n.key($0.rawValue)).tag($0) }
                }.pickerStyle(.segmented).labelsHidden()
                editablePages
            } else {
                SchemeLibraryRecoveryView(store: store)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            feedback
        }.padding(24).frame(width: SchemeManagementPage.panelWidth, height: SchemeManagementPage.panelHeight)
    }

    private var editablePages: some View {
        ZStack(alignment: .topLeading) {
            profileList
                .opacity(page == .profiles ? 1 : 0).allowsHitTesting(page == .profiles).disabled(page != .profiles).accessibilityHidden(page != .profiles)
            NewRemoteSchemeView(store: store, installed: installed, embedded: true, visible: page == .create,
                                onCancel: onClose, onCreate: onCreate)
            .opacity(page == .create ? 1 : 0).allowsHitTesting(page == .create).disabled(page != .create).accessibilityHidden(page != .create)
            ScrollView {
                SchemeImportDialog(store: store, onImport: onImport, onFailure: onImportFailure)
            }.opacity(page == .importArchive ? 1 : 0).allowsHitTesting(page == .importArchive).disabled(page != .importArchive).accessibilityHidden(page != .importArchive)
        }.frame(maxWidth: .infinity, maxHeight: .infinity).clipped()
    }
    private var profileList: some View {
        VStack(spacing: 8) {
            TextField(L10n.key("搜索方案名称"), text: $query)
                .textFieldStyle(.roundedBorder).controlSize(.regular).focused($searchFocused)
                .onExitCommand {
                    if searchFocused { searchFocused = false }
                    else { onClose() }
                }
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(schemes) { scheme in
                        let editSession = renameSession?.schemeID == scheme.id ? renameSession : nil
                        HStack(spacing: 10) {
                            SchemeListRow(scheme: scheme, editSession: editSession, showsEnabledLabel: true,
                                          onKeyboardFinish: { restoreProfileMenuFocus(scheme.id) },
                                          saveName: { saveName(scheme.id, $0) }, renameError: renameError) {
                                _ = renameSession?.submit()
                                onSelect(scheme.id)
                            } onCommit: { _ in
                                guard let editSession, renameSession?.id == editSession.id else { return }
                                renameSession = nil
                                onRenameFinished()
                            }
                            Menu { profileMenu(scheme) } label: { Image(systemName: "ellipsis") }
                                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                                .focusable().focused($focusedProfileMenu, equals: scheme.id)
                                .accessibilityLabel(scheme.displayName + " · " + L10n.key("更多"))
                        }.padding(.horizontal, 10).frame(height: 58)
                            .background(.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 7))
                            .contentShape(Rectangle())
                            .contextMenu { profileMenu(scheme) }
                            .accessibilityAction(named: Text(L10n.key("重命名"))) { beginRename(scheme.id) }
                    }
                    if schemes.isEmpty { Text(L10n.key("没有匹配方案")).foregroundStyle(.secondary).padding(20) }
                }
            }.scrollIndicators(.visible)
                .simultaneousGesture(TapGesture().onEnded { searchFocused = false })
        }.onChange(of: page) { _, _ in
            searchFocused = false
            renameSession = nil
            onRenameFinished()
        }
    }

    private func beginRename(_ id: UUID) {
        onRenameFinished()
        searchFocused = false
        renameSession = SchemeRenameSession(schemeID: id)
    }

    private func restoreProfileMenuFocus(_ id: UUID) {
        DispatchQueue.main.async {
            if renameSession == nil, page == .profiles, !searchFocused {
                focusedProfileMenu = id
            }
        }
    }

    @ViewBuilder private func profileMenu(_ scheme: RemoteScheme) -> some View {
        Button(L10n.key("打开方案")) { onSelect(scheme.id) }
        Button(L10n.key("重命名")) { beginRename(scheme.id) }
        if store.canDelete(scheme.id) {
            Divider()
            Button(L10n.key("删除方案"), role: .destructive) { onDelete(scheme) }
        }
    }
}

struct SchemeLibraryRecoveryView: View {
    @ObservedObject var store: RemoteSchemeStore
    @State private var candidates: [SchemeBackupCandidate] = []
    @State private var pending: SchemeBackupCandidate?
    @State private var restoreFailed = false

    private var hasBackupFile: Bool {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: SchemeArchiveCodec.backupDirectory.path)) ?? []
        return files.contains { $0.hasPrefix("schemes-before-keyline-v") && $0.hasSuffix(".json") }
    }

    var body: some View {
        ContentUnavailableView {
            Label(L10n.key("方案库只读"), systemImage: "lock")
        } description: {
            VStack(spacing: 8) {
                if let loadError = store.loadError {
                    Text(verbatim: loadError).font(.caption).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                }
                Text(L10n.key("可重试读取方案；恢复备份前会先验证备份并保留当前原始数据。"))
                    .font(.caption).foregroundStyle(.secondary)
                if restoreFailed {
                    Text(L10n.key("恢复备份失败，原始数据已保留。"))
                        .font(.caption).foregroundStyle(.red)
                }
            }
        } actions: {
            Button(L10n.key("重试读取")) {
                restoreFailed = false
                if !store.retryLoad() { candidates = store.availableBackups() }
            }
            ForEach(candidates.prefix(3)) { candidate in
                Button {
                    pending = candidate
                } label: {
                    HStack(spacing: 4) {
                        Text(L10n.key("恢复备份"))
                        Text(verbatim: candidate.name).lineLimit(1)
                    }
                }
            }
            Button(L10n.key(hasBackupFile ? "显示方案备份" : "显示 Keyline 支持文件夹")) {
                let folder = hasBackupFile ? SchemeArchiveCodec.backupDirectory : AppStorage.applicationSupportDirectory
                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: folder.path)
            }
        }
        .onAppear { candidates = store.availableBackups() }
        .onChange(of: store.loadError) { _, _ in candidates = store.availableBackups() }
        .alert(L10n.key("恢复方案备份？"), isPresented: Binding(
            get: { pending != nil },
            set: { if !$0 { pending = nil } }
        )) {
            Button(L10n.key("恢复备份"), role: .destructive) {
                guard let candidate = pending else { return }
                pending = nil
                restoreFailed = !store.restoreBackup(candidate)
                candidates = restoreFailed ? store.availableBackups() : []
            }
            Button(L10n.key("取消"), role: .cancel) { pending = nil }
        } message: {
            Text(L10n.key("将先保留当前原始数据并验证所选备份；失败时不会覆盖原数据。"))
        }
    }
}

@MainActor
struct KeylineAboutDialog: View {
    var onClose: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(spacing: 15) {
                Image(nsImage: LogoAsset.image).resizable().scaledToFit().frame(width: 52, height: 52)
                VStack(alignment: .leading, spacing: 5) {
                    Text(ProductIdentity.name).font(.title.weight(.semibold))
                    Text(ProductIdentity.versionAndBuild)
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                Text(L10n.key("使用说明")).font(.headline)
                Text(L10n.key("添加应用建立方案，点击遥控器按键设置快捷键。")).foregroundStyle(.secondary)
                Text(L10n.key("在设置中管理设备、音频和权限。")).foregroundStyle(.secondary)
            }.font(.callout)
            HStack {
                Spacer()
                Button(L10n.key("完成"), action: onClose).keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
            }
        }.padding(26).frame(width: 430)
    }
}

/// Editing is a local draft: Cancel never touches the library, Done creates one undo entry.
struct SchemeBindingDraft {
    enum Kind: String, CaseIterable { case inherit = "继承", custom = "自定义", disabled = "禁用" }
    var kind: Kind
    var custom: SchemeBinding?
    init(_ binding: SchemeBinding) {
        switch binding {
        case .inherit: kind = .inherit
        case .disabled: kind = .disabled
        default: kind = .custom; custom = binding
        }
    }
    var value: SchemeBinding? {
        switch kind {
        case .inherit: return .inherit
        case .disabled: return .disabled
        case .custom:
            return custom
        }
    }
    var canCommit: Bool { value != nil }
    var shortcutTitle: String {
        custom?.workspaceTitle ?? L10n.key("直接按下快捷键")
    }
}

@MainActor
struct SchemeBindingEditor: View {
    @ObservedObject var store: RemoteSchemeStore
    let schemeID: UUID
    let remote: SupportedRemoteID
    let button: RemoteButtonDefinition
    var onClose: () -> Void
    @State private var draft: SchemeBindingDraft
    @State private var recording: Bool
    @State private var rearmGuard = ShortcutRecordingTransaction.RearmGuard()
    @State private var recordingFocusRequest = 0
    @State private var failure: String?
    @State private var recordingNotice: String?
    @State private var draftBeforeRecording: SchemeBindingDraft?
    @State private var choosingKey = false
    @FocusState private var keyChooserFocused: Bool
    @State private var readingValue = false
    #if DEBUG || RECORDING_VALIDATION
    var observeSaveAction: ((@escaping () -> Void) -> Void)?
    var observeRecordingButtonAction: ((@escaping () -> Void) -> Void)?
    var observeRecordedShortcut: ((RecordedShortcut) -> Void)?
    var observeRecordingFailure: ((String) -> Void)?
    var observeRecordingFailureDraft: ((SchemeBindingDraft.Kind) -> Void)?
    #endif
    init(store: RemoteSchemeStore, schemeID: UUID, remote: SupportedRemoteID, button: RemoteButtonDefinition, onClose: @escaping () -> Void) {
        self.store = store; self.schemeID = schemeID; self.remote = remote; self.button = button; self.onClose = onClose
        let draft = SchemeBindingDraft(store.scheme(schemeID)?.binding(button.id, remote: remote) ?? .disabled)
        _draft = State(initialValue: draft); _recording = State(initialValue: draft.kind == .custom)
        switch draft.custom {
        case let .shortcut(key): _recordingNotice = State(initialValue: RecordedShortcut.keyboard(key).recordingNotice)
        case let .media(key): _recordingNotice = State(initialValue: RecordedShortcut.media(key).recordingNotice)
        default: break
        }
    }
    private var bindingTitle: String {
        guard button.remappable else { return L10n.key("遥控器功能") }
        switch draft.kind {
        case .inherit:
            return SchemeBinding.inherit.workspaceTitle(button: button.id, remote: remote, global: store.global)
        case .custom:
            return draft.shortcutTitle
        case .disabled:
            return SchemeBinding.disabled.workspaceTitle
        }
    }
    private var selectedChoice: RecordedShortcut? {
        switch draft.custom {
        case let .shortcut(key): return .keyboard(key)
        case let .media(key): return .media(key)
        default: return nil
        }
    }
    private func accept(_ choice: RecordedShortcut) {
        draft.kind = .custom
        switch choice {
        case let .keyboard(key):
            guard ShortcutRecordingSupport.isStructurallyValid(key) else {
                failure = "按键数据无效，请重新录入。"; return
            }
            draft.custom = .shortcut(key)
        case let .media(key):
            draft.custom = .media(key)
        }
        failure = nil; recordingNotice = choice.recordingNotice
    }
    var body: some View {
        let status = failure ?? (draft.kind == .custom ? recordingNotice : nil) ?? recordingHint
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                Text((store.scheme(schemeID)?.displayName ?? "") + " / " + L10n.key("按键绑定")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Text(L10n.key(button.voiceControlled ? "麦克风键" : button.workspaceTitle)).font(.title2.weight(.semibold))
            }
            VStack(alignment: .leading, spacing: 15) {
                HStack(spacing: 20) {
                    bindingOption(.custom)
                    if store.scheme(schemeID)?.isGlobal == false { bindingOption(.inherit) }
                    bindingOption(.disabled)
                    Spacer(minLength: 0)
                }
                bindingValue
                HStack {
                    Button(action: openKeyChooser) {
                        HStack { Text(L10n.key("从列表中选择…")); Spacer(); Image(systemName: "chevron.down") }
                    }
                    .frame(width: 230, height: 28)
                    .accessibilityLabel(L10n.key("选择备用按键"))
                    .focusable()
                    .focused($keyChooserFocused)
                    .onKeyPress(keys: [.space, .return]) { _ in
                        openKeyChooser()
                        return .handled
                    }
                    .anchorPreference(key: ShortcutChoicePresentationKey.self, value: .bounds) { anchor in
                        guard choosingKey else { return nil }
                        return ShortcutChoicePresentation(trigger: anchor, picker: ShortcutChoicePicker(
                            groups: ShortcutChoiceGroup.groups(), selected: selectedChoice,
                            onSelect: { choice in accept(choice); closeKeyChooser() }, onClose: closeKeyChooser))
                    }
                    Spacer(minLength: 0)
                }
            }.padding(.top, 20).frame(minHeight: 180).disabled(!button.remappable)
            Text(status.map(L10n.key) ?? " ")
                .font(.caption).foregroundStyle(failure == nil ? Color.secondary : .red)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading).frame(height: 32)
                .accessibilityHidden(status == nil)
            Divider()
            HStack(spacing: 8) {
                Spacer()
                Button(L10n.key("取消"), action: onClose)
                    .keyboardShortcut(!readingValue && !choosingKey ? .cancelAction : nil)
                Button(L10n.key(button.remappable ? "保存绑定" : "关闭窗口"), action: saveBinding)
                    .buttonStyle(.borderedProminent).disabled(button.remappable && !draft.canCommit)
            }.padding(.top, 16)
        }.padding(24).frame(width: 470)
            .background {
                if recording && !choosingKey && draft.kind == .custom && button.remappable {
                    KeyboardEventCaptureView(onCapture: { finishRecording(.keyboard($0)) }, onMediaCapture: { finishRecording(.media($0)) },
                        onFailure: handleRecordingFailure, rearmGuard: rearmGuard, focusRequest: recordingFocusRequest,
                        onRecordingCancelled: { [request = recordingFocusRequest] in
                            if recordingFocusRequest == request {
                                recording = false
                                restoreDraftAfterFailedRecording()
                            }
                        })
                        .frame(width: 1, height: 1).accessibilityHidden(true)
                }
            }
            .allowsHitTesting(!choosingKey)
            .accessibilityHidden(choosingKey)
            .onExitCommand {
                if choosingKey { closeKeyChooser() }
                else if readingValue { toggleDetails() }
                else { onClose() }
            }
            .onChange(of: bindingTitle) { _, _ in readingValue = false }
    }

    private func openKeyChooser() {
        recording = false
        draftBeforeRecording = nil
        keyChooserFocused = false
        choosingKey = true
    }

    private func closeKeyChooser() {
        choosingKey = false
        DispatchQueue.main.async {
            if !choosingKey { keyChooserFocused = true }
        }
    }

    private func toggleDetails() {
        recording = false
        draftBeforeRecording = nil
        readingValue.toggle()
    }
    private func beginRecording() {
        if !recording { draftBeforeRecording = draft }
        draft.kind = .custom
        failure = nil
        recording = true
        recordingFocusRequest += 1
    }
    private func pauseAutomaticRecording() {
        if recordingFocusRequest == 0 {
            recording = false
            draftBeforeRecording = nil
        }
    }
    private func restoreDraftAfterFailedRecording() {
        guard let baseline = draftBeforeRecording else { return }
        draft = baseline
        draftBeforeRecording = nil
    }
    private func finishRecording(_ choice: RecordedShortcut) {
        draftBeforeRecording = nil
        accept(choice)
        recording = false
        #if DEBUG || RECORDING_VALIDATION
        observeRecordedShortcut?(choice)
        #endif
    }
    private func handleRecordingFailure(_ message: String) {
        failure = message
        restoreDraftAfterFailedRecording()
        #if DEBUG || RECORDING_VALIDATION
        observeRecordingFailure?(message)
        observeRecordingFailureDraft?(draft.kind)
        #endif
    }

    private var recordingHint: String? {
        guard button.remappable, draft.kind == .custom, draft.custom != nil,
              !recording, !readingValue, !choosingKey else { return nil }
        return "点击重新录入"
    }

    private func saveBinding() {
        guard button.remappable else { onClose(); return }
        guard let value = draft.value else { failure = "请先录入快捷键"; return }
        let saved = store.setBinding(value, button: button.id, remote: remote, scheme: schemeID)
        if saved { onClose() }
        else { failure = store.error; store.dismissError() }
    }

    private var bindingValue: some View {
        let label = L10n.key(draft.kind == .custom && !recording && draft.custom != nil ? "点击重新录入" : "录入快捷键")
        let recordingControl: (label: String, action: () -> Void)? =
            button.remappable ? (label, { beginRecording() }) : nil
        let value = BindingValueText(title: bindingTitle, isReading: readingValue,
                                     toggleDetails: { toggleDetails() }, onOverflow: { pauseAutomaticRecording() },
                                     recordingControl: recordingControl, keyboardActivation: draft.kind != .custom)
        let control = value
            .foregroundStyle(draft.kind == .custom ? Color.accentColor : Color.secondary)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 9))
            .overlay {
                RoundedRectangle(cornerRadius: 9)
                    .strokeBorder(recording ? Color.accentColor : .primary.opacity(0.18), lineWidth: recording ? 2 : 1)
                    .allowsHitTesting(false)
            }
        #if DEBUG || RECORDING_VALIDATION
        // Let the hidden native fixture invoke this exact Button action without
        // sending an accessibility request or posting a synthetic click.
        return control.onAppear {
            observeRecordingButtonAction?(beginRecording)
            observeSaveAction?(saveBinding)
        }
        #else
        return control
        #endif
    }

    private func bindingOption(_ kind: SchemeBindingDraft.Kind) -> some View {
        Button {
            readingValue = false
            failure = nil
            if kind == .custom {
                beginRecording()
            } else {
                draftBeforeRecording = nil
                draft.kind = kind
                recording = false
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: draft.kind == kind ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(draft.kind == kind ? Color.accentColor : Color.secondary)
                Text(L10n.key(kind.rawValue))
            }.font(.system(size: 12))
        }.buttonStyle(.plain).accessibilityAddTraits(draft.kind == kind ? [.isSelected] : [])
    }
}

struct BindingValueText: View {
    static let disclosureWidth: CGFloat = 28

    static let fonts: [Font] = [CGFloat(22), 18, 15].map { .system(size: $0, weight: .medium) }
    static let textHeight: CGFloat = 64
    static let horizontalInset: CGFloat = 12
    static let height: CGFloat = 76

    let title: String
    var isReading = false
    var toggleDetails: (() -> Void)?
    var onOverflow: (() -> Void)?
    var recordingControl: (label: String, action: () -> Void)?
    var keyboardActivation = false
    @FocusState private var disclosureFocused: Bool

    var body: some View {
        GeometryReader { geometry in
            let width = max(0, geometry.size.width - Self.disclosureWidth - 2 * Self.horizontalInset)
            let size = CGSize(width: geometry.size.width, height: Self.height)
            ViewThatFits(in: .vertical) {
                ForEach(Self.fonts.indices, id: \.self) { index in
                    let font = Self.fonts[index]
                    BindingValueFit(textWidth: width, textHeight: Self.textHeight, previewSize: size) {
                        recordButton {
                            compactValue(font: font)
                                .frame(width: width, height: Self.textHeight)
                                .padding(.leading, Self.horizontalInset)
                                .frame(width: size.width, height: size.height, alignment: .leading)
                        }
                        value(font: font, lineLimit: 2).hidden().accessibilityHidden(true)
                        value(font: font, lineLimit: nil).hidden().accessibilityHidden(true)
                    }
                }
                overflow(width: width)
                    .onAppear { onOverflow?() }
            }
            .frame(width: size.width, height: size.height, alignment: .leading)
        }
        .frame(height: Self.height)
    }

    @ViewBuilder
    private func recordButton<Label: View>(@ViewBuilder label: () -> Label) -> some View {
        if let recordingControl {
            let button = Button(action: recordingControl.action) { label().contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .accessibilityLabel(recordingControl.label)
                .accessibilityValue(title)
                .help(recordingControl.label)
            if keyboardActivation {
                button.focusable()
                    .onKeyPress(keys: [.space, .return]) { _ in
                        recordingControl.action()
                        return .handled
                    }
            } else {
                button
            }
        } else {
            label()
        }
    }

    private func compactValue(font: Font) -> some View {
        value(font: font, lineLimit: 2)
            .accessibilityRepresentation {
                if recordingControl == nil { Text(title) }
            }
    }

    private func overflow(width: CGFloat) -> some View {
        ScrollViewReader { scroll in
            HStack(spacing: 0) {
                Group {
                    if isReading {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 0) {
                                Color.clear.frame(height: 0).id(false).accessibilityHidden(true)
                                Text(title).font(.system(size: 13))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Color.clear.frame(height: 0).id(true).accessibilityHidden(true)
                            }.padding(.horizontal, 4)
                        }
                        .scrollIndicators(.visible)
                        .foregroundStyle(Color.primary)
                        .clipped()
                        .frame(width: width, height: Self.textHeight)
                        .padding(.leading, Self.horizontalInset)
                    } else {
                        recordButton {
                            compactValue(font: Self.fonts[Self.fonts.count - 1])
                                .frame(width: width, height: Self.textHeight)
                                .padding(.leading, Self.horizontalInset)
                                .frame(height: Self.height)
                        }
                    }
                }
                if let toggleDetails {
                    Button {
                        toggleDetails()
                        disclosureFocused = true
                    } label: {
                        Image(systemName: isReading ? "xmark.circle" : "info.circle")
                            .font(.system(size: 14))
                            .frame(width: Self.disclosureWidth, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(Color.secondary)
                    .accessibilityLabel(L10n.key(isReading ? "关闭绑定详情" : "显示完整绑定"))
                    .focusable()
                    .focused($disclosureFocused)
                    .onKeyPress(.space) { toggleDetails(); return .handled }
                    .onKeyPress(.return) { toggleDetails(); return .handled }
                    .onKeyPress(.escape) {
                        guard isReading else { return .ignored }
                        toggleDetails()
                        return .handled
                    }
                    .keyboardShortcut(isReading ? .cancelAction : nil)
                    .onKeyPress(keys: [.home, .end, .pageUp, .pageDown, .upArrow, .downArrow]) { press in
                        guard isReading else { return .ignored }
                        let end = [.end, .pageDown, .downArrow].contains(press.key)
                        scroll.scrollTo(end, anchor: end ? .bottom : .top)
                        return .handled
                    }
                } else {
                    Color.clear.frame(width: Self.disclosureWidth).accessibilityHidden(true)
                }
            }
            .frame(width: width + Self.disclosureWidth + 2 * Self.horizontalInset, height: Self.height, alignment: .leading)
        }
    }

    private func value(font: Font, lineLimit: Int?) -> some View {
        Text(title).font(font)
            .multilineTextAlignment(.center)
            .lineLimit(lineLimit)
            .truncationMode(.tail)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct BindingValueFit: Layout {
    let textWidth: CGFloat
    let textHeight: CGFloat
    let previewSize: CGSize

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        // Measure the text independently of the preview button and reserved icon slot.
        let textProposal = ProposedViewSize(width: textWidth, height: nil)
        let limited = subviews[1].sizeThatFits(textProposal)
        let full = subviews[2].sizeThatFits(textProposal)
        let fits = full.height <= limited.height && full.height <= textHeight
        return CGSize(width: previewSize.width, height: previewSize.height + (fits ? 0 : 1))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(previewSize))
    }
}

@MainActor
struct NewRemoteSchemeView: View {
    @ObservedObject var store: RemoteSchemeStore
    @ObservedObject var installed: InstalledApplicationCatalog
    var embedded = false
    var visible = true
    var editingScope: UUID? = nil
    var onCancel: () -> Void
    var onCreate: (UUID) -> Void
    private enum Mode: Hashable {
        case applications, identifier
    }

    @State private var mode = Mode.applications
    @State private var bundleIdentifier = ""
    @State private var applicationImport = ApplicationSchemeImport()
    @State private var failure: String?
    @State private var showingIdentifierHelp = false
    @State private var applicationQuery = ""
    private var matchingApplications: [ApplicationSelection.Application] {
        installed.applications.filter { applicationQuery.isEmpty || $0.name.localizedCaseInsensitiveContains(applicationQuery) || $0.bundleIdentifier.localizedCaseInsensitiveContains(applicationQuery) }
    }
    private var identifier: String {
        bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if !embedded {
                HStack {
                    Text(L10n.key("关联应用"))
                        .font(.title2.weight(.semibold))
                    Spacer()
                    WorkspaceCloseButton(action: onCancel)
                }
            }
            Picker(L10n.key("选择方式"), selection: $mode) {
                Text(L10n.key("选择应用")).tag(Mode.applications)
                Text(L10n.key("手动输入标识符")).tag(Mode.identifier)
            }.pickerStyle(.segmented).labelsHidden()
                .onChange(of: mode) { _, _ in failure = nil }

            if mode == .applications {
                applicationList
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(L10n.key("应用标识")).font(.system(size: 12, weight: .medium))
                        TextField("com.example.app", text: $bundleIdentifier)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel(L10n.key("应用标识"))
                            .onChange(of: bundleIdentifier) { _, _ in failure = nil }
                        if !identifier.isEmpty && !RemoteSchemeStore.isValidBundleIdentifier(identifier) {
                            Text(L10n.key("请输入有效的应用标识，例如 com.example.app。"))
                                .font(.caption).foregroundStyle(.red)
                        }
                        InstantDisclosure(title: "如何获取应用标识？", expanded: $showingIdentifierHelp) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(L10n.key("已有标识符：填写应用的 Bundle ID，例如 com.apple.Safari。")).dialogHelp()
                                Text(L10n.key("查找标识符：复制命令，粘贴到终端运行，选中应用后复制输出。")).dialogHelp()
                                TerminalCommandBlock(command: Self.identifierCommand)
                            }.padding(.top, 6)
                        }.font(.caption)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if let failure {
                Text(L10n.key(failure)).font(.caption).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if mode == .identifier {
                HStack {
                    Spacer()
                    Button(L10n.key(editingScope == nil ? "创建方案" : "使用此应用")) {
                        commitIdentifier(identifier, appName: installed.applications.first { $0.bundleIdentifier == identifier }?.name ?? identifier)
                    }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                        .disabled(!RemoteSchemeStore.isValidBundleIdentifier(identifier))
                }
            }
        }.padding(embedded ? 4 : 27)
            .frame(width: embedded ? nil : 560)
            .frame(height: embedded ? nil : 455)
            .task(id: visible && mode == .applications) {
                if visible && mode == .applications { await installed.load() }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                if visible && mode == .applications { Task { await installed.load() } }
            }
    }

    static let identifierCommand = #"""
    app=$(/usr/bin/osascript -e 'POSIX path of (choose file of type {"com.apple.application-bundle"})') &&
      /usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "${app%/}/Contents/Info.plist"
    """#

    private var applicationList: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField(L10n.key("搜索应用程序"), text: $applicationQuery).textFieldStyle(.roundedBorder)
                Button(L10n.key("从磁盘选择应用…"), action: chooseApplication)
            }
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(matchingApplications) { app in
                        Button { loadApplication(app.url) } label: {
                            HStack(spacing: 12) {
                                Image(nsImage: ApplicationIconAsset.image(at: app.url)).resizable().scaledToFit().frame(width: 30, height: 30)
                                Text(app.name).lineLimit(1)
                                Spacer()
                                if store.scheme(editingScope)?.scope.bundleIdentifier == app.bundleIdentifier {
                                    Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                                }
                            }.padding(.horizontal, 12).frame(height: 50).contentShape(Rectangle())
                        }.buttonStyle(.plain).help(app.url.path)
                    }
                    if matchingApplications.isEmpty {
                        Text(L10n.key(installed.hasScanned ? "没有匹配的应用" : "正在查找应用…"))
                            .foregroundStyle(.secondary).padding(20)
                    }
                }
            }.background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        }
    }
    private func defaultSchemeName(_ appName: String) -> String {
        store.availableName(base: ApplicationSelection.schemeName(appName: appName))
    }
    private func commitIdentifier(_ identifier: String, appName: String) {
        let displayName = String(appName.prefix(120))
        if let editingScope {
            if store.associateApplication(editingScope, bundleIdentifier: identifier, name: displayName) { onCreate(editingScope) }
            else { failure = store.error; store.dismissError() }
        } else if let id = store.create(name: defaultSchemeName(appName),
                                        scope: .application(bundleIdentifier: identifier, name: displayName)) {
            onCreate(id)
        } else { failure = store.error; store.dismissError() }
    }
    private func chooseApplication() {
        let panel = NSOpenPanel()
        ApplicationSelection.configure(panel)
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        if panel.runModal() == .OK, let url = panel.url { loadApplication(url) }
    }
    private func loadApplication(_ url: URL) {
        guard applicationImport.savedID == nil else { return }
        guard let application = ApplicationSelection.read(url) else {
            failure = "无法读取此应用的标识，请重新选择或手动填写。"
            return
        }
        ApplicationIconAsset.remember(application.url, bundleIdentifier: application.bundleIdentifier)
        if editingScope != nil {
            commitIdentifier(application.bundleIdentifier, appName: application.name)
        } else if let id = applicationImport.save(application, name: defaultSchemeName(application.name), store: store) {
            onCreate(id)
        } else { failure = store.error; store.dismissError() }
    }
}

@MainActor
struct SchemeImportDialog: View {
    let store: RemoteSchemeStore
    var onImport: (RemoteSchemeStore.ImportImpact, Int?) -> Void
    var onFailure: (String) -> Void

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "doc.badge.arrow.up").font(.system(size: 24)).foregroundStyle(.secondary)
            Button(L10n.key("选择方案文件…"), action: chooseFile).buttonStyle(.borderedProminent)
            Text(L10n.key("如果文件包含默认方案，导入会新增未启用的副本，不改动当前方案。可撤销。"))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }.frame(maxWidth: .infinity).padding(22)
            .background(.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 9))
            .padding(4)
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.prompt = L10n.key("导入方案")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let revision = store.revision
        if let impact = store.importFile(url) {
            let recovery: Int?
            if case .addsDefaultCopy = impact, store.revision != revision { recovery = store.revision }
            else { recovery = nil }
            onImport(impact, recovery)
        } else {
            let error = store.error ?? L10n.key("无法读取方案文件")
            store.dismissError()
            onFailure(error)
        }
    }
}

private extension Text {
    func dialogHelp() -> some View {
        font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

@MainActor
private struct WorkspaceCloseButton: View {
    var action: () -> Void
    var body: some View {
        Button(action: action) { Image(systemName: "xmark") }
            .buttonStyle(.plain).keyboardShortcut(.cancelAction)
            .accessibilityLabel(L10n.key("关闭窗口"))
    }
}

/// These sections reveal content already owned by the view without animating its layout.
struct InstantDisclosure<Content: View>: View {
    let title: String
    @Binding var expanded: Bool
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) { expanded.toggle() }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .frame(width: 12).accessibilityHidden(true)
                    Text(L10n.key(title))
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
                .accessibilityValue(L10n.key(expanded ? "已展开" : "已折叠"))
            if expanded { content }
        }
    }
}

@MainActor
struct TerminalCommandBlock: View {
    let command: String
    @State private var copiedCommand = false

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Text("$").foregroundStyle(Color(white: 0.62)).accessibilityHidden(true)
            Text(command).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                NSPasteboard.general.clearContents()
                copiedCommand = NSPasteboard.general.setString(command, forType: .string)
            } label: {
                Image(systemName: copiedCommand ? "checkmark" : "doc.on.doc")
                    .frame(width: 24, height: 22).contentShape(Rectangle())
            }.buttonStyle(.plain)
                .accessibilityLabel(L10n.key(copiedCommand ? "已复制" : "复制命令"))
                .help(L10n.key(copiedCommand ? "已复制" : "复制命令"))
        }
        .font(.system(.caption, design: .monospaced))
        .foregroundStyle(Color(white: 0.92))
        .padding(10)
        .background(Color(white: 0.13), in: RoundedRectangle(cornerRadius: 7))
    }
}
