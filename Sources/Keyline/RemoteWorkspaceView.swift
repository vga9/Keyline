import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Native workbench. The scheme repository is injected; constructing this view never starts hardware.
@MainActor
struct RemoteWorkspaceView: View {
    @ObservedObject var store: RemoteSchemeStore
    @ObservedObject var console: ConsoleViewModel
    @StateObject private var installedApplications = InstalledApplicationCatalog()
    @StateObject private var updateCheck = KeylineUpdateCheck()
    @State private var selected: UUID?
    @State private var renameSession: SchemeRenameSession?
    @State private var managementRenameSession: SchemeRenameSession?
    @State private var remote: SupportedRemoteID = .chromecast
    @State private var settings = false
    @FocusState private var searchFocused: Bool
    @FocusState private var focusedScheme: UUID?
    @State private var restoredSidebarFocus: UUID?
    @State private var nativeSidebarFocus: UUID?
    @State private var showsSidebarKeyboardFocus = false
    @State private var query = ""
    @State private var filter = SchemeFilter.all
    @State private var editingButton: String?
    @State private var choosingDevice = false
    @State private var managementPage = SchemeManagementPage.profiles
    @State private var showingDonation = false
    @State private var managingSchemes = false
    @State private var showingAbout = false
    @State private var association: UUID?
    @State private var showingSchemeActions = false
    @FocusState private var firstSchemeActionFocused: Bool
    @State private var notice: String?
    @State private var noticeDetails: String?
    @State private var operationError: String?
    @State private var renameError: String?
    @State private var enableConflictID: UUID?
    @State private var recovery: SchemeRecovery?
    @State private var noticeTask: Task<Void, Never>?
    @State private var settingsPage = KeylineSettingsView.generalPage
    @State private var physicalButtons = Set<String>()
    @State private var language = AppLanguage.selected
    @SwiftUI.AppStorage("keyline.highlightButtons") private var highlightButtons = true
    @State private var fileError: String?
    @State private var helperFailureOperation: HIDHelperAdminOperation?
    @State private var foregroundBundle: String? = RemoteSchemeRuntime.frontBundle
    init(store: RemoteSchemeStore, console: ConsoleViewModel,
         initialRemote: SupportedRemoteID = .chromecast, showSettings: Bool = false,
         initialEditingButton: String? = nil, showCreation: Bool = false,
         showDeviceChooser: Bool = false, showImport: Bool = false,
         initialSettingsPage: Int = KeylineSettingsView.generalPage,
         showSchemeActions: Bool = false) {
        self.store = store; self.console = console
        _remote = State(initialValue: initialRemote)
        _settings = State(initialValue: showSettings)
        _settingsPage = State(initialValue: initialSettingsPage)
        _showingSchemeActions = State(initialValue: showSchemeActions)
        _editingButton = State(initialValue: initialEditingButton)
        _choosingDevice = State(initialValue: showDeviceChooser)
        _managingSchemes = State(initialValue: showImport || showCreation)
        _managementPage = State(initialValue: showImport ? .importArchive : showCreation ? .create : .profiles)
        _selected = State(initialValue: store.schemes.first(where: { $0.enabled && !$0.isGlobal })?.id ?? store.global?.id)
    }
    private enum SchemeFilter: String, CaseIterable { case all = "全部", enabled = "已启用", disabled = "未启用" }
    private var current: RemoteScheme? { store.scheme(selected) }
    private var visible: [RemoteScheme] {
        store.schemes.filter {
            (query.isEmpty || $0.displayName.localizedCaseInsensitiveContains(query)) &&
            (filter == .all || (filter == .enabled ? $0.enabled : !$0.enabled))
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar.frame(width: 235)
            Divider()
            VStack(spacing: 0) {
                if settings {
                    KeylineSettingsView(console: console, remote: remote, page: $settingsPage, updateCheck: updateCheck,
                                        showError: { fileError = $0 }, showDonation: { showingDonation = true })
                }
                else if let current { workbench(current) }
                else {
                    if store.loadError != nil {
                        SchemeLibraryRecoveryView(store: store)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ContentUnavailableView(L10n.key("选择方案"), systemImage: "rectangle.stack",
                                               description: Text(L10n.key("在侧边栏选择或新建方案")))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                Divider()
                workspaceFooter(showsBaseStatus: true)
            }
            .frame(minWidth: 820, maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))
            .simultaneousGesture(TapGesture().onEnded { searchFocused = false })
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .frame(minWidth: 1060, minHeight: 790)
        .disabled(showingSchemeActions)
        .accessibilityHidden(showingSchemeActions)
        .overlayPreferenceValue(SchemeActionsAnchor.self) { anchor in
            if showingSchemeActions, let anchor, let current {
                GeometryReader { geometry in
                    let button = geometry[anchor]
                    let width: CGFloat = 224
                    ZStack(alignment: .topLeading) {
                        Color.clear.contentShape(Rectangle()).onTapGesture { showingSchemeActions = false }
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            schemeMenu(current, dismiss: { showingSchemeActions = false })
                        }
                        .buttonStyle(SchemeActionRowStyle())
                        .padding(6).frame(width: width)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
                        .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(.primary.opacity(0.14)).allowsHitTesting(false) }
                        .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
                        .offset(x: max(8, button.maxX - width), y: button.maxY + 6)
                        .task { firstSchemeActionFocused = true }
                        .onExitCommand { showingSchemeActions = false }
                        .accessibilityIdentifier("scheme-actions-panel")
                    }
                }
            }
        }
        .simultaneousGesture(TapGesture().onEnded { showsSidebarKeyboardFocus = false })
        .onChange(of: settings) { _, _ in showingSchemeActions = false; enableConflictID = nil }
        .onChange(of: selected) { _, selection in
            showingSchemeActions = false
            enableConflictID = nil
            if nativeSidebarFocus != selection { nativeSidebarFocus = nil }
            if restoredSidebarFocus != selection { restoredSidebarFocus = nil }
        }
        .onChange(of: presentingModal) { _, value in
            if value { showingSchemeActions = false; enableConflictID = nil }
        }

        .task { await installedApplications.load() }
        .onReceive(NotificationCenter.default.publisher(for: .keylineOpenAbout)) { _ in
            dismissModal(); showingAbout = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .keylineOpenSettings)) { _ in
            dismissModal(); settingsPage = KeylineSettingsView.generalPage; settings = true
        }
        .onReceive(NotificationCenter.default.publisher(for: KeylinePreferences.changed)) { _ in language = AppLanguage.selected }
        .onReceive(console.$helperAdminFailure.compactMap { $0 }) { _ in
            DispatchQueue.main.async { presentPendingHelperAdminFailure() }
        }
        .onChange(of: fileError) { _, error in
            if error == nil { DispatchQueue.main.async { presentPendingHelperAdminFailure() } }
        }
        .onAppear {
            foregroundBundle = RemoteSchemeRuntime.frontBundle
            if selected == nil { selected = store.schemes.first(where: { $0.enabled && !$0.isGlobal })?.id ?? store.global?.id }
            DispatchQueue.main.async { presentPendingHelperAdminFailure() }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didActivateApplicationNotification)) { _ in
            foregroundBundle = RemoteSchemeRuntime.frontBundle
        }
        .onReceive(NotificationCenter.default.publisher(for: RemoteSchemeRuntime.physicalButtonNotification)) { note in
            guard let info = note.userInfo, let device = info["remote"] as? String,
                  let button = info["button"] as? String, let down = info["down"] as? Bool else { return }
            let key = device + "." + button
            if button == "*" { physicalButtons = physicalButtons.filter { !$0.hasPrefix(device + ".") } }
            else if down { physicalButtons.insert(key) } else { physicalButtons.remove(key) }
        }
        // Keep the background disabled without removing/reinserting its entire AX tree.
        // The in-window overlay owns modal interaction; dismissal must not depend on a
        // later hardware publication to rebuild the background interaction graph.
        .disabled(presentingModal)
        .overlay {
            if presentingModal {
                ZStack {
                    Color.black.opacity(0.20).ignoresSafeArea().onTapGesture {
                        guard fileError == nil,
                              !showingDonation, !showingAbout else { return }
                        if managingSchemes { managingSchemes = false }
                        else if choosingDevice { choosingDevice = false }
                        else if association != nil { association = nil }
                    }
                    if let error = fileError {
                        WorkspaceModal {
                            VStack(alignment: .leading, spacing: 18) {
                                Text(L10n.key("无法完成操作")).font(.headline)
                                Text(L10n.key(error)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                                HStack {
                                    if helperFailureOperation == .repair || helperFailureOperation == .update {
                                        Button(L10n.key("卸载按键助手"), role: .destructive) {
                                            helperFailureOperation = nil
                                            console.performHelperAdminAction(.uninstall)
                                            fileError = nil
                                        }
                                    }
                                    Spacer()
                                    Button(L10n.key("好")) {
                                        helperFailureOperation = nil
                                        fileError = nil
                                    }
                                        .keyboardShortcut(.defaultAction)
                                        .navigationProbe("workspace.errorModal.dismiss")
                                }
                            }.padding(24).frame(width: 380)
                        }
                    } else if showingDonation {
                        WorkspaceModal { DonationDialog { showingDonation = false } }
                    } else if showingAbout {
                        WorkspaceModal { KeylineAboutDialog { showingAbout = false } }
                    } else if managingSchemes {
                        WorkspaceModal {
                            SchemeManagementDialog(store: store, installed: installedApplications, onClose: cancelEditOrDismissModal,
                                page: $managementPage, renameSession: $managementRenameSession,
                                onCreate: { id in selected = id; settings = false; managingSchemes = false; showOperationResult("已新建方案") },
                                onImport: { impact, revision in
                                    let details = store.normalizationNotices.map(L10n.key).joined(separator: "\n")
                                    store.dismissNormalizationNotices()
                                    let noticeDetails = details.isEmpty ? nil : details
                                    switch impact {
                                    case let .addsDefaultCopy(id):
                                        let previousSelection = selected
                                        selected = id
                                        settings = false
                                        searchFocused = false
                                        query = ""
                                        if filter == .enabled { filter = .all }
                                        editingButton = nil
                                        managingSchemes = false
                                        managementPage = .profiles
                                        if let revision {
                                            recovery = SchemeRecovery(title: "撤销导入", revision: revision, selection: previousSelection)
                                        }
                                        restoreSidebarFocus(to: id)
                                        showOperationResult("已导入，方案未启用", details: noticeDetails)
                                    case .addsApplicationSchemes:
                                        restoreSelection()
                                        managementPage = .profiles
                                        if let revision { recovery = SchemeRecovery(title: "撤销导入", revision: revision, selection: selected) }
                                        showOperationResult("已导入，方案未启用", details: noticeDetails)
                                    }
                                },
                                onImportFailure: { message in
                                    noticeTask?.cancel()
                                    notice = nil
                                    noticeDetails = nil
                                    operationError = message
                                },
                                onSelect: { id in selected = id; settings = false; managingSchemes = false },
                                onDelete: { scheme in
                                    deleteScheme(scheme)
                                },
                                saveName: saveRowName, onRenameFinished: { renameError = nil }, renameError: renameError,
                                feedback: AnyView(workspaceFooter(showsBaseStatus: false)))
                        }
                    } else if choosingDevice {
                        WorkspaceModal {
                            RemoteDeviceChooser(remote: $remote, console: console) { choosingDevice = false }
                        }
                    } else if let association {
                        WorkspaceModal {
                            NewRemoteSchemeView(store: store, installed: installedApplications, editingScope: association, onCancel: { self.association = nil }) { _ in
                                self.association = nil; showOperationResult("已修改应用范围")
                            }.id(association)
                        }
                    } else if let scheme = current, let id = editingButton,
                              let button = RemoteProfiles.button(id: id, for: remote) {
                        WorkspaceModal {
                            SchemeBindingEditor(store: store, schemeID: scheme.id, remote: remote, button: button,
                                                onClose: { editingButton = nil }).id(scheme.id.uuidString + remote.rawValue + button.id)
                        }
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlayPreferenceValue(ShortcutChoicePresentationKey.self) { presentation in
                        if let presentation { presentation }
                    }
                    .onExitCommand { cancelEditOrDismissModal() }
            }
        }
        .clipped()
        .onChange(of: presentingModal) { _, visible in WorkspaceMouseTrace.modalChanged(visible) }
        .onChange(of: remote) { _, _ in editingButton = nil }
        .onChange(of: managementPage) { _, page in
            if page != .importArchive { operationError = nil }
        }
        .onChange(of: managingSchemes) { _, visible in
            if !visible {
                operationError = nil
                renameError = nil
                managementRenameSession = nil
            }
        }
        .onDisappear { noticeTask?.cancel() }
        .environment(\.locale, language.locale)
    }

    private var presentingModal: Bool { showingDonation || showingAbout || managingSchemes || choosingDevice || association != nil || editingButton != nil || fileError != nil }
    private func presentPendingHelperAdminFailure() {
        guard fileError == nil, let failure = console.takeHelperAdminFailure() else { return }
        fileError = failure.messageKey
        helperFailureOperation = failure.feedback.operation
    }
    private func cancelEditOrDismissModal() {
        if editingButton != nil, fileError == nil { return } // The binding editor owns Escape.
        if managingSchemes && managementRenameSession != nil {
            managementRenameSession = nil
            renameError = nil
        } else {
            dismissModal()
        }
    }
    private func dismissModal() {
        managementRenameSession = nil
        managingSchemes = false; showingAbout = false; showingDonation = false
        if fileError != nil { fileError = nil; helperFailureOperation = nil }
        else if choosingDevice { choosingDevice = false }
        else if association != nil { association = nil }
        else { editingButton = nil }
    }

    private var sidebar: some View {
        let rowInset: CGFloat = 12
        let contentInset = rowInset + 10
        return VStack(alignment: .leading, spacing: 0) {
            Button { searchFocused = false; choosingDevice = true } label: {
                VStack(alignment: .leading, spacing: 16) {
                    Image(nsImage: LogoAsset.image).resizable().scaledToFit()
                        .frame(width: 40, height: 40)
                        .padding(.leading, -2) // Align the visible mark past the SVG's transparent edge.
                    HStack(spacing: 8) {
                        Text(L10n.key("Chromecast 遥控器")).font(.subheadline.weight(.semibold)).lineLimit(1)
                        Spacer(minLength: 0)
                        if let battery = console.battery {
                            Label("\(battery.percent)%", systemImage: battery.symbolName).font(.caption).fixedSize()
                        }
                    }.frame(height: 17)
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel(L10n.key("更换遥控器"))
                .padding(.horizontal, contentInset).padding(.top, 30).padding(.bottom, 23)
            HStack(spacing: 7) {
                TextField(L10n.key("搜索方案"), text: $query)
                    .textFieldStyle(.roundedBorder).controlSize(.small).focused($searchFocused)
                    .onExitCommand { searchFocused = false }
                Menu {
                    ForEach(SchemeFilter.allCases, id: \.self) { option in
                        Button { filter = option; searchFocused = false } label: {
                            if filter == option { Label(L10n.key(option.rawValue), systemImage: "checkmark") }
                            else { Text(L10n.key(option.rawValue)) }
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text("\(visible.count)").font(.caption2).monospacedDigit()
                            .frame(width: 30, alignment: .trailing).foregroundStyle(.secondary)
                        Image(systemName: filter == .all ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                    }
                }
                .id(language.rawValue).menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel(L10n.key("筛选方案"))
                    .accessibilityValue(L10n.key(filter.rawValue) + " · " + String(visible.count))
                    .help(L10n.key(filter.rawValue))
            }.padding(.horizontal, contentInset).padding(.bottom, 8)
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        schemeGroup("默认方案", items: visible.filter(\.isGlobal))
                        schemeGroup("应用方案", items: visible.filter { !$0.isGlobal })
                        if visible.isEmpty { Text(L10n.key("没有匹配方案。\n试试其他名称或清除筛选。")).foregroundStyle(.secondary).padding(16) }
                    }.padding(.horizontal, rowInset)
                }
                .onChange(of: restoredSidebarFocus) { _, id in
                    if let id { scroll.scrollTo(id) }
                }
            }.simultaneousGesture(TapGesture().onEnded { searchFocused = false })
                .onKeyPress(phases: .down) { _ in
                    showsSidebarKeyboardFocus = true
                    return .ignored
                }
            Spacer(minLength: 0)
            Divider().padding(.horizontal, contentInset)
            Button {
                searchFocused = false
                managementPage = .profiles
                managingSchemes = true
            } label: {
                Label(L10n.key("方案管理"), systemImage: "square.stack.3d.up")
                    .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                    .contentShape(Rectangle())
            }.buttonStyle(.plain).padding(.horizontal, rowInset).padding(.top, 9)
            Button { searchFocused = false; settingsPage = KeylineSettingsView.generalPage; settings = true; editingButton = nil } label: {
                Label(L10n.key("设置"), systemImage: "gearshape").frame(maxWidth: .infinity, alignment: .leading).padding(10)
                    .background(settings ? Color.accentColor.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 7))
            }.navigationProbe("sidebar.settings").buttonStyle(.plain).padding(.horizontal, rowInset).padding(.bottom, 16)
                .accessibilityAddTraits(settings ? [.isSelected] : [])
        }
        .background(Color.primary.opacity(0.025))
        .defaultFocus($focusedScheme, selected)
        .onChange(of: focusedScheme) { _, id in
            if id != nil && NSApp.currentEvent?.type == .keyDown { showsSidebarKeyboardFocus = true }
        }
        .task {
            await Task.yield()
            if !settings && !presentingModal && !searchFocused && focusedScheme == nil {
                focusedScheme = selected
            }
        }
    }
    @ViewBuilder private func schemeGroup(_ title: String, items: [RemoteScheme]) -> some View {
        if !items.isEmpty {
            Text(L10n.key(title) + " · " + String(items.count)).font(.caption).foregroundStyle(.secondary).padding(.horizontal, 10).padding(.top, 14).padding(.bottom, 4)
            ForEach(items) { item in
                let startRename = { _ = beginSidebarRename(item.id) }
                let editSession = renameSession?.schemeID == item.id ? renameSession : nil
                SchemeListRow(scheme: item, editSession: editSession, showsEnabledLabel: false,
                              onKeyboardFinish: { restoreSidebarFocus(to: item.id) },
                              saveName: { saveRowName(item.id, $0) }, renameError: renameError,
                              openProbeID: "sidebar.scheme.\(item.id.uuidString)") {
                    searchFocused = false
                    let canMoveFocus = renameSession?.submit() != false
                    selected = item.id
                    settings = false
                    editingButton = nil
                    if canMoveFocus { requestSidebarFocus(to: item.id) }
                } onCommit: { _ in
                    guard let editSession, renameSession?.id == editSession.id else { return }
                    renameSession = nil
                    renameError = nil
                }
                .focusable()
                .focused($focusedScheme, equals: item.id)
                .focusEffectDisabled()
                .onKeyPress(.return) {
                    guard focusedScheme == item.id, renameFocusedSidebarRow(item.id) else { return .ignored }
                    return .handled
                }
                .padding(.horizontal, 10).padding(.vertical, 9)
                .background(!settings && selected == item.id ? Color.accentColor.opacity(0.14) : .clear,
                            in: RoundedRectangle(cornerRadius: 8))
                .overlay {
                    if showsSidebarKeyboardFocus && (nativeSidebarFocus == item.id || focusedScheme == item.id)
                        && renameSession == nil && !settings && !presentingModal {
                        RoundedRectangle(cornerRadius: 8).strokeBorder(.secondary, style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
                            .allowsHitTesting(false)
                    }
                }
                .contentShape(Rectangle())
                .accessibilityAddTraits(!settings && selected == item.id ? [.isSelected] : [])
                .accessibilityAction(named: Text(L10n.key("重命名")), startRename)
                .id(item.id)
                .background {
                    SidebarSchemeInteraction(
                        requestsFocus: restoredSidebarFocus == item.id,
                        onFocus: { focused in
                            if focused {
                                guard restoredSidebarFocus == nil || restoredSidebarFocus == item.id else { return }
                                nativeSidebarFocus = item.id
                                restoredSidebarFocus = nil
                            } else if nativeSidebarFocus == item.id {
                                nativeSidebarFocus = nil
                            }
                        },
                        onReturn: {
                            guard restoredSidebarFocus == nil, nativeSidebarFocus == item.id else { return false }
                            return renameFocusedSidebarRow(item.id)
                        },
                        menu: {
                            guard !presentingModal, !showingSchemeActions,
                                  renameSession?.schemeID != item.id, renameSession?.submit() != false,
                                  let scheme = store.scheme(item.id) else { return nil }
                            return sidebarMenu(scheme, rename: startRename)
                        }
                    )
                }
            }
        }
    }

    private func renameFocusedSidebarRow(_ id: UUID) -> Bool {
        guard !settings, !searchFocused, beginSidebarRename(id) else { return false }
        showsSidebarKeyboardFocus = true
        return true
    }

    @discardableResult
    private func beginSidebarRename(_ id: UUID) -> Bool {
        guard !presentingModal, !showingSchemeActions, renameSession == nil,
              visible.contains(where: { $0.id == id }) else { return false }
        searchFocused = false
        renameError = nil
        nativeSidebarFocus = nil
        renameSession = SchemeRenameSession(schemeID: id)
        return true
    }

    private func requestSidebarFocus(to id: UUID) {
        focusedScheme = nil
        restoredSidebarFocus = id
    }

    private func restoreSidebarFocus(to id: UUID) {
        // The native field editor must detach before the row can take focus again.
        DispatchQueue.main.async {
            guard renameSession == nil, !searchFocused, !settings, !presentingModal,
                  visible.contains(where: { $0.id == id }) else { return }
            requestSidebarFocus(to: id)
        }
    }

    private func workbench(_ scheme: RemoteScheme) -> some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 17) {
                HStack(alignment: .top, spacing: 18) {
                    VStack(alignment: .leading, spacing: 10) {
                        SchemeTitleView(title: scheme.displayName, save: { saveSchemeName(scheme.id, $0) }) {
                            HStack(spacing: 7) {
                                SchemeApplicationIcon(scope: scheme.scope).frame(width: 15, height: 15)
                                if scheme.isGlobal {
                                    Text(scheme.scope.title)
                                    if store.isBuiltInDefault(scheme.id) { Text("· " + L10n.key("内置")) }
                                } else {
                                    Button {
                                        association = scheme.id
                                    } label: {
                                        HStack(spacing: 7) {
                                            Text(scheme.scope.title).lineLimit(1).truncationMode(.tail)
                                                .frame(maxWidth: 300, alignment: .leading)
                                                .fixedSize(horizontal: true, vertical: false)
                                            Image(systemName: "info.circle").accessibilityHidden(true)
                                        }.contentShape(Rectangle())
                                    }.buttonStyle(.plain)
                                        .help(L10n.key("更换关联应用") + (scheme.scope.bundleIdentifier.map { "\n" + $0 } ?? ""))
                                }
                            }.font(.caption).foregroundStyle(.secondary)
                        }.privacyLayoutProbe("workspace.schemeTitle.\(scheme.id.uuidString)")
                            .id(scheme.id)
                    }
                    Spacer(minLength: 16)
                    HStack(spacing: 15) {
                        Toggle(L10n.key("启用方案"), isOn: Binding(get: { store.scheme(scheme.id)?.enabled ?? false }, set: { value in
                            enableConflictID = nil
                            if value, let other = store.conflictingScheme(for: scheme) {
                                operationError = nil
                                store.dismissError()
                                enableConflictID = other.id
                                return
                            }
                            setSchemeEnabled(scheme, value: value)
                        })).toggleStyle(.switch).controlSize(.small)
                        Button { showingSchemeActions.toggle() } label: {
                            Image(systemName: "ellipsis").frame(width: 25, height: 20).contentShape(Rectangle())
                        }.navigationProbe("workspace.scheme.\(scheme.id.uuidString)").buttonStyle(.plain)
                            .accessibilityLabel(L10n.key("方案选项"))
                            .anchorPreference(key: SchemeActionsAnchor.self, value: .bounds) { $0 }
                    }.padding(.top, 6)
                }
            }.padding(.horizontal, 36).padding(.top, 34).padding(.bottom, 26)
            Divider().padding(.horizontal, 36)
            RemoteLeaderWorkbench(remote: remote, scheme: scheme, global: store.global,
                                  selectedButton: $editingButton, pressedButtons: highlightButtons ? physicalButtons : [])


        }
    }
    private struct SchemeAction {
        let title: String
        let run: () -> Void
    }

    private func schemeActionGroups(_ scheme: RemoteScheme, rename: (() -> Void)? = nil) -> [[SchemeAction]] {
        var operations: [SchemeAction] = []
        if let rename { operations.append(SchemeAction(title: "重命名", run: rename)) }
        operations.append(SchemeAction(title: "复制方案") {
            guard let id = store.duplicate(scheme.id) else { return }
            selected = id
            settings = false
            searchFocused = false
            query = ""
            if filter == .enabled { filter = .all }
            editingButton = nil
            restoreSidebarFocus(to: id)
            showOperationResult("已复制，副本未启用，启用设置未变")
        })
        operations.append(SchemeAction(title: "导出方案…") { exportScheme(scheme) })
        var bindings: [SchemeAction] = []
        if scheme.preset != nil {
            bindings.append(SchemeAction(title: "重置默认绑定") {
                performSchemeChange("已重置绑定") { store.reset(scheme.id) }
            })
        }
        if !scheme.isGlobal {
            bindings.append(SchemeAction(title: "全部继承默认方案") {
                performSchemeChange("已继承默认方案") { store.inheritAllBindings(scheme.id) }
            })
        }
        var groups = [operations]
        if !bindings.isEmpty { groups.append(bindings) }
        if store.canDelete(scheme.id) {
            groups.append([SchemeAction(title: "删除方案") {
                deleteScheme(scheme)
            }])
        }
        return groups
    }

    @ViewBuilder private func schemeMenu(_ scheme: RemoteScheme, dismiss: @escaping () -> Void) -> some View {
        let groups = schemeActionGroups(scheme)
        ForEach(groups.indices, id: \.self) { index in
            if index > 0 { Divider() }
            ForEach(groups[index], id: \.title) { action in
                let delete = action.title == "删除方案"
                let button = Button(role: delete ? .destructive : nil) {
                    dismiss()
                    action.run()
                } label: {
                    Text(L10n.key(action.title))
                }.accessibilityLabel(L10n.key(action.title))
                if action.title == "复制方案" { button.focused($firstSchemeActionFocused) }
                else { button }
            }
        }
    }

    private func sidebarMenu(_ scheme: RemoteScheme, rename: @escaping () -> Void) -> NSMenu {
        let menu = NSMenu()
        let groups = schemeActionGroups(scheme, rename: rename)
        for (index, group) in groups.enumerated() {
            if index > 0 { menu.addItem(.separator()) }
            for action in group {
                menu.addItem(SidebarSchemeMenuItem(title: L10n.key(action.title), run: action.run))
            }
        }
        return menu
    }

    private func setSchemeEnabled(_ scheme: RemoteScheme, value: Bool) {
        let before = store.revision
        let previousDefault = store.global
        guard store.update(scheme.id, { $0.enabled = value }) else { return }
        operationError = nil
        guard scheme.isGlobal, store.revision != before else { return }
        recovery = SchemeRecovery(title: "撤销默认切换", revision: store.revision, selection: scheme.id)
        if !value {
            showOperationResult("默认已暂停，未匹配和继承按键停用")
        } else if let previousDefault, previousDefault.enabled, previousDefault.id != scheme.id {
            showOperationResult(String(format: L10n.key("“%@”已替换“%@”"), scheme.displayName, previousDefault.displayName))
        } else {
            showOperationResult(String(format: L10n.key("活动默认：%@"), scheme.displayName))
        }
    }

    private func deleteScheme(_ scheme: RemoteScheme) {
        guard store.delete(scheme.id) else { return }
        recovery = SchemeRecovery(title: "撤销删除", revision: store.revision, selection: scheme.id)
        restoreSelection()
        showOperationResult(String(format: L10n.key("已删除“%@”"), scheme.displayName))
    }
    private func recoverSchemeOperation() {
        guard let recovery, recovery.title(at: store.revision) != nil, store.undo() else { return }
        self.recovery = nil
        if let id = recovery.selection, store.scheme(id) != nil {
            selected = id
            if !visible.contains(where: { $0.id == id }) {
                query = ""
                filter = .all
            }
            managingSchemes = false
            if recovery.title == "撤销删除" {
                renameSession = nil
                renameError = nil
                searchFocused = false
                focusedScheme = nil
                showsSidebarKeyboardFocus = true
                restoredSidebarFocus = id
            } else {
                restoreSidebarFocus(to: id)
            }
        } else {
            restoreSelection()
        }
        if let current = store.global, current.enabled {
            showOperationResult(String(format: L10n.key("已撤销，活动默认：%@"), current.displayName))
        } else {
            showOperationResult("已撤销，默认仍暂停")
        }
    }
    private func restoreSelection() {
        if store.scheme(selected) == nil { selected = store.global?.id }
    }
    private func performSchemeChange(_ message: String, _ change: () -> Bool) {
        let before = store.revision
        guard change(), store.revision != before else { return }
        recovery = SchemeRecovery(title: "撤销批量修改", revision: store.revision, selection: selected)
        restoreSelection()
        showOperationResult(message)
    }
    private func saveRowName(_ id: UUID, _ name: String) -> Bool {
        renameError = saveSchemeName(id, name)
        return renameError == nil
    }

    private func saveSchemeName(_ id: UUID, _ name: String) -> String? {
        let before = store.revision
        guard store.update(id, { $0.name = name }) else {
            let error = store.error ?? "未能重命名方案"
            store.dismissError()
            return error
        }
        if store.revision != before { showOperationResult("已重命名方案") }
        return nil
    }

    private func showOperationResult(_ message: String, details: String? = nil) {
        noticeTask?.cancel()
        operationError = nil
        enableConflictID = nil
        notice = message
        noticeDetails = details
        noticeTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(8))
            if !Task.isCancelled {
                notice = nil
                noticeDetails = nil
            }
        }
    }
    private func exportScheme(_ scheme: RemoteScheme) {
        let panel = NSSavePanel(); panel.allowedContentTypes = [.json]; panel.nameFieldStringValue = "\(scheme.displayName).json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try store.exportScheme(scheme.id).write(to: url, options: .atomic); showOperationResult("已导出方案") }
        catch { operationError = error.localizedDescription }
    }

    private func workspaceFooter(showsBaseStatus: Bool) -> some View {
        let state = WorkspaceFooterState.resolve(capture: console.keyboardCaptureStatus(for: remote),
            helper: console.helperFooterIssue,
            bluetoothGranted: console.bluetoothGranted, transportConnected: console.chromecastConnected,
            bleConnected: console.chromecastBLEConnected,
            bluetoothRadio: console.bluetoothRadioState, hasSeenRemote: console.hasSeenRemote,
            editingKeyline: RemoteSchemeRuntime.isKeyline(foregroundBundle),
            audioIssue: console.audioIssue,
            hasMapping: store.global?.enabled == true || store.activeApplication(foregroundBundle) != nil)
        let showFeedback = !showsBaseStatus || !managingSchemes
        let activeSettingsDestination: WorkspaceFooterState.Destination? = {
            guard settings, showsBaseStatus else { return nil }
            switch settingsPage {
            case KeylineSettingsView.privacyPage: return .privacy
            case KeylineSettingsView.devicesPage: return .devices
            default: return nil
            }
        }()
        let footerRecovery = recovery?.title(at: store.revision)
        let normalization = store.normalizationNotices
        let feedbackNotice = notice ?? (normalization.isEmpty ? nil : "方案已整理")
        let feedbackDetails = noticeDetails ?? (notice == nil && !normalization.isEmpty ? normalization.map(L10n.key).joined(separator: "\n") : nil)
        let feedbackError = store.loadError ?? operationError ?? store.error
        let enabledScheme = current.flatMap { store.conflictingScheme(for: $0) }
        let conflict = !settings && enabledScheme?.id == enableConflictID ? enabledScheme : nil
        return WorkspaceFooterView(state: state, showsBaseStatus: showsBaseStatus,
                                   activeSettingsDestination: activeSettingsDestination,
                                   notice: showFeedback ? feedbackNotice : nil, noticeDetails: feedbackDetails,
                                   operationError: showFeedback ? feedbackError : nil, enableConflict: showFeedback ? conflict : nil,
                                   recoveryTitle: showFeedback ? footerRecovery : nil,
                                   onRecover: recoverSchemeOperation,
                                   onViewConflict: { id in
            if !visible.contains(where: { $0.id == id }) {
                query = ""
                filter = .all
            }
            selected = id
            editingButton = nil
            focusedScheme = id
        }) { destination in
            settingsPage = destination == .privacy ? KeylineSettingsView.privacyPage : KeylineSettingsView.devicesPage
            settings = true
        }
    }
}

struct SchemeRecovery {
    let title: String
    let revision: Int
    let selection: UUID?

    func title(at currentRevision: Int) -> String? {
        revision == currentRevision ? title : nil
    }
}

struct WorkspaceFooterView: View {
    let state: WorkspaceFooterState
    var showsBaseStatus = true
    var activeSettingsDestination: WorkspaceFooterState.Destination? = nil
    var notice: String? = nil
    var noticeDetails: String? = nil
    var operationError: String? = nil
    var enableConflict: RemoteScheme? = nil
    var recoveryTitle: String? = nil
    var onRecover: () -> Void = {}
    var onViewConflict: (UUID) -> Void = { _ in }
    var navigate: (WorkspaceFooterState.Destination) -> Void

    var body: some View {
        HStack(spacing: 9) {
            if showsBaseStatus, !state.isBlank {
                Image(systemName: state.symbol).foregroundStyle(state.tint)
                    .font(.system(size: 12, weight: .semibold)).accessibilityHidden(true)
                    .privacyLayoutProbe("footer.statusIcon")
                Text(state.localizedTitle).lineLimit(1).minimumScaleFactor(0.8).foregroundStyle(.primary)
                    .fontWeight(state.emphasized ? .medium : .regular)
                    .layoutPriority(2)
                    .privacyLayoutProbe("footer.status")
            }
            if let operationError {
                Label(L10n.key(operationError), systemImage: "exclamationmark.circle")
                    .foregroundStyle(.red).lineLimit(2).layoutPriority(1)
                    .help(L10n.key(operationError))
                    .accessibilityAddTraits(.updatesFrequently)
                    .privacyLayoutProbe("footer.operationError")
            } else if let enableConflict {
                let message = String(format: L10n.key("此应用已启用“%@”，请先停用原方案。"), enableConflict.name)
                Label(message, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.orange).lineLimit(2).layoutPriority(1)
                    .help(message).accessibilityAddTraits(.updatesFrequently)
            } else if let notice {
                Label(L10n.key(notice), systemImage: "checkmark.circle")
                    .privacyLayoutProbe("footer.notice")
                    .foregroundStyle(.secondary).lineLimit(1)
                    .help(noticeDetails ?? L10n.key(notice))
                    .accessibilityAddTraits(.updatesFrequently)
            }
            Spacer(minLength: 8)
            if operationError == nil, let enableConflict {
                Button(L10n.key("查看已启用方案")) { onViewConflict(enableConflict.id) }
                    .buttonStyle(.bordered).controlSize(.small).fixedSize()
            }
            if let recoveryTitle {
                Button(L10n.key(recoveryTitle), action: onRecover)
                    .buttonStyle(.bordered).controlSize(.small)
            }
            if showsBaseStatus, !state.isBlank, let destination = state.destination, destination != activeSettingsDestination {
                Button(L10n.key(destination == .privacy ? "权限与隐私" : "设备与音频")) {
                    navigate(destination)
                }.navigationProbe("footer.destination.\(destination == .privacy ? "privacy" : "devices")")
                    .buttonStyle(.bordered).controlSize(.small)
                    .privacyLayoutProbe("footer.destination")
            }
        }.font(.system(size: 12)).padding(.horizontal, showsBaseStatus ? 36 : 0)
            .frame(height: showsBaseStatus ? 46 : 30)
            .background(showsBaseStatus && !state.isBlank ? state.tint.opacity(state.emphasized ? 0.09 : 0.035) : .clear)
    }
}

/// A single page-level status reminder, resolved from highest to lowest layer.
/// It never executes helper/permission actions itself; at most one page entry.
enum WorkspaceFooterState: Equatable {
    case coreSetup
    case permissions
    case accessibilityPermission
    case inputMonitoringPermission
    case helperIssue(HelperFooterIssue)
    case captureFailed(HIDOpenFailure)
    case bluetooth
    case bluetoothOff
    case bluetoothUnsupported
    case noRemoteDetected
    case disconnected
    case blank
    case voiceDisconnected
    case voiceNotReady
    case audioIssue(String)
    case pausedInKeyline
    case noMapping
    case mappingAvailable

    /// Core layer before Bluetooth/connection/normal context. Permissions
    /// missing never mask a real helper problem because helper is resolved
    /// from raw capture + installation status by the caller.
    static func coreIssue(capture: KeyboardCaptureStatus, helper: HelperFooterIssue?) -> Self? {
        let effectiveHelper = helper ?? Self.helperIssue(from: capture)
        var missing: MissingKeyboardPermissions?
        var failure: HIDOpenFailure?
        switch capture {
        case .permissionsMissing(let value): missing = value
        case .hidOpenFailed(let value):
            if !value.isHelperRelated { failure = value }
        case .waitingForHID, .ready: break
        }
        if effectiveHelper != nil, missing != nil { return .coreSetup }
        if let effectiveHelper { return .helperIssue(effectiveHelper) }
        if let missing {
            switch missing {
            case .both: return .permissions
            case .accessibility: return .accessibilityPermission
            case .inputMonitoring: return .inputMonitoringPermission
            }
        }
        if let failure { return .captureFailed(failure) }
        return nil
    }

    private static func helperIssue(from capture: KeyboardCaptureStatus) -> HelperFooterIssue? {
        guard case .hidOpenFailed(let failure) = capture else { return nil }
        switch failure {
        case .helperNotInstalled: return .notInstalled
        case .helperNeedsUpdate: return .needsUpdate
        case .helperNeedsReinstall, .helperUnavailable: return .needsRepair
        case .helperApprovalRequired: return .approvalRequired
        default: return nil
        }
    }

    static func resolve(capture: KeyboardCaptureStatus, helper: HelperFooterIssue?,
                        bluetoothGranted: Bool, transportConnected: Bool,
                        bleConnected: Bool, bluetoothRadio: BluetoothRadioState,
                        hasSeenRemote: Bool, editingKeyline: Bool,
                        audioIssue: String?, hasMapping: Bool) -> Self {
        if let core = coreIssue(capture: capture, helper: helper) { return core }
        if !bluetoothGranted { return .bluetooth }
        if !transportConnected {
            switch bluetoothRadio {
            case .poweredOff: return .bluetoothOff
            case .unsupported: return .bluetoothUnsupported
            case .unknown, .poweredOn: return hasSeenRemote ? .disconnected : .noRemoteDetected
            }
        }
        if capture == .waitingForHID { return .blank }
        if !bleConnected {
            return audioIssue == nil ? .voiceDisconnected : .voiceNotReady
        }
        if let audioIssue { return .audioIssue(audioIssue) }
        if editingKeyline { return .pausedInKeyline }
        return hasMapping ? .mappingAvailable : .noMapping
    }

    var title: String {
        switch self {
        case .coreSetup: "需要完成按键接管设置"
        case .permissions: "按键权限不足"
        case .accessibilityPermission: "缺少辅助功能权限"
        case .inputMonitoringPermission: "缺少输入监控权限"
        case .helperIssue(let issue): issue.titleKey
        case .captureFailed(let failure): failure.messageKey
        case .bluetooth: "语音键需要蓝牙权限"
        case .bluetoothOff: "蓝牙已关闭"
        case .bluetoothUnsupported: "蓝牙不可用"
        case .noRemoteDetected: "未检测到遥控器"
        case .disconnected: "等待遥控器连接"
        case .blank: ""
        case .voiceDisconnected: "普通按键可用，语音键未连接"
        case .voiceNotReady: "遥控器语音尚未就绪"
        case .audioIssue(let title): title
        case .pausedInKeyline: "在 Keyline 中暂停按键映射"
        case .noMapping: "当前无匹配方案"
        case .mappingAvailable: "按键映射可用"
        }
    }

    var isBlank: Bool { self == .blank }

    var localizedTitle: String {
        if case .blank = self { return "" }
        if case .captureFailed(let failure) = self { return failure.localizedMessage }
        return L10n.key(title)
    }

    enum Tone { case neutral, ready, attention, failure }

    var tone: Tone {
        switch self {
        case .coreSetup, .permissions, .accessibilityPermission, .inputMonitoringPermission,
             .helperIssue, .bluetooth, .bluetoothOff, .bluetoothUnsupported,
             .voiceDisconnected, .voiceNotReady, .audioIssue:
            .attention
        case .captureFailed(let failure): failure.isHelperRelated ? .attention : .failure
        case .mappingAvailable: .ready
        case .blank, .noRemoteDetected, .disconnected, .pausedInKeyline, .noMapping: .neutral
        }
    }
    var emphasized: Bool { tone == .attention || tone == .failure }
    var tint: Color {
        switch tone {
        case .neutral: .secondary
        case .ready: .green
        case .attention: .orange
        case .failure: .red
        }
    }
    var symbol: String {
        switch self {
        case .coreSetup, .permissions, .accessibilityPermission, .inputMonitoringPermission,
             .helperIssue, .bluetooth:
            "exclamationmark.shield.fill"
        case .captureFailed, .audioIssue, .bluetoothOff, .bluetoothUnsupported:
            "exclamationmark.triangle.fill"
        case .mappingAvailable: "checkmark.circle.fill"
        case .pausedInKeyline: "pause.circle"
        case .disconnected, .noRemoteDetected, .voiceDisconnected, .voiceNotReady:
            "circle.dotted"
        case .noMapping: "minus.circle"
        case .blank: ""
        }
    }

    enum Destination { case privacy, devices }

    var destination: Destination? {
        switch self {
        case .coreSetup, .permissions, .accessibilityPermission, .inputMonitoringPermission,
             .helperIssue, .bluetooth:
            return .privacy
        case .captureFailed(let failure):
            if failure.isHelperRelated { return .privacy }
            switch failure {
            case .notPermitted, .notPrivileged: return .privacy
            case .exclusiveAccess: return .devices
            default: return nil
            }
        case .bluetoothOff, .bluetoothUnsupported, .noRemoteDetected, .disconnected,
             .voiceDisconnected, .voiceNotReady, .audioIssue:
            return .devices
        case .blank, .pausedInKeyline, .noMapping, .mappingAvailable:
            return nil
        }
    }
}

private struct SchemeActionsAnchor: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

private struct SchemeActionRowStyle: ButtonStyle {
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout)
            .foregroundStyle(configuration.role == .destructive ? Color.red : Color.primary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(configuration.isPressed || hovering ? Color.accentColor.opacity(0.15) : .clear,
                        in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}

@MainActor
private struct SchemeTitleView<Subtitle: View>: View {
    let title: String
    var save: (String) -> String?
    @ViewBuilder var subtitle: () -> Subtitle
    @State private var editSession: UUID?
    @State private var error: String?
    @FocusState private var focusedRename: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                if let editSession {
                    InlineSchemeNameField(title: title, onKeyboardFinish: restoreRenameFocus, validationError: error,
                                          save: { name in
                        error = save(name)
                        return error == nil
                    }) { _ in
                        self.editSession = nil
                        error = nil
                    }.id(editSession).frame(width: 300, height: 26)
                } else {
                    SchemeNameText(title: title).font(.system(size: 20, weight: .semibold))
                        .frame(maxWidth: 300, alignment: .leading)
                        .fixedSize(horizontal: true, vertical: false)
                        .help(title)
                        .onTapGesture(count: 2) { editSession = UUID() }
                    Button { editSession = UUID() } label: { Image(systemName: "pencil").font(.caption) }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .focusable().focused($focusedRename)
                        .accessibilityLabel(L10n.key("修改方案名称")).help(L10n.key("修改方案名称"))
                }
            }.frame(height: 26, alignment: .leading)
            Group {
                if let error { SchemeRenameErrorText(error: error) }
                else { subtitle() }
            }.frame(height: 15, alignment: .leading)
        }
    }

    private func restoreRenameFocus() {
        DispatchQueue.main.async {
            if editSession == nil { focusedRename = true }
        }
    }
}

private struct SchemeRenameErrorText: View {
    let error: String
    var compact = false

    private var displayError: String {
        guard compact else { return error }
        switch error {
        case "方案名称需要 1–80 个字符": return "请输入 1–80 个字符"
        case RemoteSchemeStore.duplicateNameError: return "名称已被使用"
        default: return error
        }
    }

    var body: some View {
        Text(L10n.key(displayError)).font(.caption).foregroundStyle(.red).lineLimit(1)
            .accessibilityLabel(L10n.key(error))
            .help(L10n.key(error)).accessibilityAddTraits(.updatesFrequently)
    }
}

/// Native row focus and menu placement use the same row bounds.
private struct SidebarSchemeInteraction: NSViewRepresentable {
    var requestsFocus: Bool
    var onFocus: (Bool) -> Void
    var onReturn: () -> Bool
    var menu: () -> NSMenu?

    func makeNSView(context: Context) -> Responder { Responder() }

    func updateNSView(_ view: Responder, context: Context) {
        view.onFocus = onFocus
        view.onReturn = onReturn
        view.makeMenu = menu
        view.requestsFocus = requestsFocus
    }

    static func dismantleNSView(_ view: Responder, coordinator: ()) {
        view.detach()
    }

    final class Responder: NSView {
        var onFocus: (Bool) -> Void = { _ in }
        var onReturn: () -> Bool = { false }
        var makeMenu: () -> NSMenu? = { nil }
        var requestsFocus = false {
            didSet { if requestsFocus && !oldValue { scheduleFocus() } }
        }
        private var monitor: Any?

        override var acceptsFirstResponder: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            detach()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) { [weak self] event in
                guard let self, let window = self.window, event.window === window,
                      event.type == .rightMouseDown || event.modifierFlags.contains(.control) else { return event }
                let click = event.locationInWindow
                let row = self.convert(self.bounds, to: nil)
                let visibleRow = row.intersection(self.convert(self.visibleRect, to: nil))
                guard visibleRow.contains(click), self.showMenu(for: visibleRow) else { return event }
                return nil
            }
            if requestsFocus { scheduleFocus() }
        }

        func detach() {
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        }

        private func scheduleFocus() {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.requestsFocus, let window = self.window else { return }
                if window.firstResponder === self { self.onFocus(true) }
                else { window.makeFirstResponder(self) }
            }
        }

        override func becomeFirstResponder() -> Bool {
            onFocus(true)
            return true
        }

        override func resignFirstResponder() -> Bool {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window?.firstResponder !== self else { return }
                self.onFocus(false)
            }
            return true
        }

        override func keyDown(with event: NSEvent) {
            switch event.keyCode {
            case 36, 76:
                if !onReturn() { super.keyDown(with: event) }
            case 48:
                if event.modifierFlags.contains(.shift) { window?.selectPreviousKeyView(self) }
                else { window?.selectNextKeyView(self) }
            default:
                super.keyDown(with: event)
            }
        }

        private func showMenu(for windowRow: NSRect) -> Bool {
            guard let window, let menu = makeMenu() else { return false }
            let row = window.convertToScreen(windowRow)
            let center = NSPoint(x: row.midX, y: row.midY)
            guard let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? window.screen else { return false }
            let frame = screen.visibleFrame
            let size = menu.size
            // Align with the scheme name after the row padding and icon.
            let leading = max(frame.minX + 4, min(row.minX + 48, frame.maxX - size.width - 4))
            let below = row.minY - 4
            let above = row.maxY + size.height - 4
            let top = below - size.height >= frame.minY + 4 ? below : min(above, frame.maxY - 4)
            let anchor = window.convertPoint(fromScreen: NSPoint(x: leading, y: top))
            menu.popUp(positioning: nil, at: convert(anchor, from: nil), in: self)
            return true
        }
    }
}

private final class SidebarSchemeMenuItem: NSMenuItem {
    private let run: () -> Void

    init(title: String, run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(performAction), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("Scheme menu items are created in code") }

    @objc private func performAction() {
        // Let AppKit finish tracking and restore its first responder before an action moves focus.
        DispatchQueue.main.async(execute: run)
    }
}

private struct SchemeNameText: View {
    let title: String

    var body: some View {
        if let suffix = RemoteScheme.copySuffix(in: title) {
            HStack(spacing: 0) {
                Text(String(title[..<suffix.lowerBound])).lineLimit(1).truncationMode(.tail)
                Text(String(title[suffix])).lineLimit(1).fixedSize(horizontal: true, vertical: false)
            }
            .accessibilityRepresentation { Text(title) }
        } else {
            Text(title).lineLimit(1).truncationMode(.tail)
        }
    }
}

@MainActor
struct InlineSchemeNameField: NSViewRepresentable {
    let title: String
    var font: NSFont = .systemFont(ofSize: 20, weight: .semibold)
    var registerSubmit: ((@escaping () -> Bool) -> Void)?
    var onKeyboardFinish: () -> Void = {}
    var validationError: String? = nil
    var save: (String) -> Bool = { _ in true }
    let finish: (String?) -> Void

    func makeCoordinator() -> Editor { Editor(finish: finish) }
    func makeNSView(context: Context) -> NSTextField {
        let field = NativeField(string: title)
        field.cell = RenameCell(textCell: title)
        field.font = font
        field.isEditable = true
        field.isBordered = false
        field.drawsBackground = false
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.lineBreakMode = .byTruncatingTail
        field.setAccessibilityLabel(L10n.key("方案名称"))
        field.setAccessibilityHelp(validationError.map(L10n.key))
        let editor = context.coordinator
        field.delegate = editor
        editor.onKeyboardFinish = onKeyboardFinish
        editor.save = save
        editor.start(field)
        registerSubmit? { [weak field, weak editor] in
            guard let field, let editor else { return true }
            return editor.submit(field)
        }
        return field
    }
    func updateNSView(_ field: NSTextField, context: Context) {
        field.setAccessibilityHelp(validationError.map(L10n.key))
        context.coordinator.finish = finish
        context.coordinator.save = save
        context.coordinator.onKeyboardFinish = onKeyboardFinish
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSTextField, context: Context) -> CGSize? {
        guard let width = proposal.width else { return nil }
        return CGSize(width: width, height: proposal.height ?? nsView.fittingSize.height)
    }

    static func dismantleNSView(_ field: NSTextField, coordinator: Editor) {
        coordinator.stop()
        field.delegate = nil
    }

    @MainActor final class NativeField: NSTextField {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { (delegate as? Editor)?.attach(self) }
        }
    }

    @MainActor final class RenameCell: NSTextFieldCell {
        private let renameEditor = RenameTextView(frame: .zero)

        override func fieldEditor(for controlView: NSView) -> NSTextView? {
            renameEditor.isFieldEditor = true
            renameEditor.cancel = { [weak controlView] in
                ((controlView as? NSTextField)?.delegate as? Editor)?.cancel()
            }
            return renameEditor
        }
    }

    @MainActor private final class RenameTextView: NSTextView {
        var cancel: () -> Void = {}
        override func keyDown(with event: NSEvent) {
            if event.keyCode == 53, !hasMarkedText() {
                cancel()
            } else {
                super.keyDown(with: event)
            }
        }
        override func cancelOperation(_ sender: Any?) {
            if hasMarkedText() { super.cancelOperation(sender) }
            else { cancel() }
        }
    }

    @MainActor final class Editor: NSObject, NSTextFieldDelegate {
        var finish: (String?) -> Void
        var save: (String) -> Bool = { _ in true }
        var onKeyboardFinish: () -> Void = {}
        private var eventMonitor: Any?
        private var focusObservers: [NSObjectProtocol] = []
        private var finished = false
        private var originalName = ""
        private var draft: String?

        init(finish: @escaping (String?) -> Void) { self.finish = finish }

        func start(_ field: NSTextField) {
            originalName = field.stringValue
            attach(field)
        }

        func attach(_ field: NSTextField) {
            guard !finished, let window = field.window, eventMonitor == nil else { return }
            eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self, weak field] event in
                guard let self, let field, let window = field.window else { return event }
                if event.type == .keyDown {
                    guard let editor = field.currentEditor(), window.firstResponder === editor,
                          event.window == nil || event.window === window else { return event }
                    // Give the input method first chance to cancel uncommitted composition.
                    if event.keyCode == 53, (field.currentEditor() as? NSTextView)?.hasMarkedText() != true {
                        self.cancel()
                        return nil
                    }
                } else {
                    self.handleClick(event, in: field)
                }
                return event
            }
            let center = NotificationCenter.default
            focusObservers = [
                center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self, weak field] _ in
                    Task { @MainActor in
                        if let field { self?.requestFocus(field) }
                    }
                },
                center.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { [weak self, weak field] _ in
                    Task { @MainActor in
                        if let field { self?.requestFocus(field) }
                    }
                },
            ]
            requestFocus(field)
        }

        private func requestFocus(_ field: NSTextField) {
            DispatchQueue.main.async { [weak self, weak field] in
                guard let self, let field, !self.finished, field.window != nil, field.currentEditor() == nil else { return }
                field.selectText(nil)
                if let textView = field.currentEditor() as? NSTextView {
                    let caret = NSRange(location: field.stringValue.utf16.count, length: 0)
                    textView.setSelectedRange(caret)
                    textView.scrollRangeToVisible(caret)
                }
            }
        }

        @discardableResult
        func handleClick(_ event: NSEvent, in field: NSTextField) -> Bool {
            guard event.window === field.window,
                  !field.bounds.contains(field.convert(event.locationInWindow, from: nil)) else { return true }
            return submit(field)
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField,
                  let editor = field.currentEditor() as? NSTextView, !editor.hasMarkedText() else { return }
            draft = editor.string
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            let movement = notification.userInfo?[NSText.movementUserInfoKey] as? Int
            if movement == NSTextMovement.cancel.rawValue {
                cancel()
            } else if let field = notification.object as? NSTextField {
                if !submit(field, fromKeyboard: movement == NSTextMovement.return.rawValue) {
                    field.stringValue = draft ?? field.stringValue
                }
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            if command == #selector(NSResponder.cancelOperation(_:)) {
                cancel()
                return true
            }
            if command == #selector(NSResponder.insertNewline(_:)), let field = control as? NSTextField {
                submit(field, fromKeyboard: true)
                return true
            }
            return false
        }

        @discardableResult
        func submit(_ field: NSTextField, fromKeyboard: Bool = false) -> Bool {
            guard !finished else { return true }
            let draft = field.currentEditor()?.string ?? self.draft ?? field.stringValue
            if draft == originalName {
                complete(nil, fromKeyboard: fromKeyboard)
                return true
            }
            self.draft = draft
            let name = draft.trimmingCharacters(in: .whitespacesAndNewlines)
            guard save(name) else { return false }
            complete(name, fromKeyboard: fromKeyboard)
            return true
        }

        func cancel() { complete(nil, fromKeyboard: true) }

        func stop() {
            finished = true
            if let eventMonitor { NSEvent.removeMonitor(eventMonitor); self.eventMonitor = nil }
            focusObservers.forEach(NotificationCenter.default.removeObserver)
            focusObservers.removeAll()
        }

        private func complete(_ name: String?, fromKeyboard: Bool) {
            guard !finished else { return }
            stop()
            finish(name)
            if fromKeyboard { onKeyboardFinish() }
        }
    }
}

/// All custom dialogs stay inside the workbench, centered and bounded by its content.
private struct WorkspaceModal<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        ViewThatFits(in: .vertical) {
            content.fixedSize(horizontal: false, vertical: true)
            ScrollView { content }.fixedSize(horizontal: true, vertical: false)
        }
            .background {
            RoundedRectangle(cornerRadius: 14).fill(Color(nsColor: .windowBackgroundColor))
                .onTapGesture {}
        }
            .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(.primary.opacity(0.10)) }
            .shadow(color: .black.opacity(0.20), radius: 24, y: 10)
            .padding(24)
    }
}

@MainActor
final class SchemeRenameSession {
    let schemeID: UUID
    let id = UUID()
    var submit: () -> Bool = { true }

    init(schemeID: UUID) { self.schemeID = schemeID }
}

@MainActor
struct SchemeListRow: View {
    let scheme: RemoteScheme
    let editSession: SchemeRenameSession?
    let showsEnabledLabel: Bool
    var onKeyboardFinish: () -> Void = {}
    var saveName: (String) -> Bool = { _ in true }
    var renameError: String? = nil
    var openProbeID: String? = nil
    let onOpen: () -> Void
    let onCommit: (String?) -> Void

    var body: some View {
        HStack(spacing: 10) {
            SchemeApplicationIcon(scope: scheme.scope).frame(width: 28, height: 28)
            VStack(alignment: .leading, spacing: 4) {
                ZStack(alignment: .leading) {
                    SchemeNameText(title: scheme.displayName).opacity(editSession == nil ? 1 : 0)
                        .accessibilityHidden(editSession != nil)
                    if let editSession {
                        InlineSchemeNameField(title: scheme.displayName, font: .systemFont(ofSize: NSFont.systemFontSize),
                                              registerSubmit: { editSession.submit = $0 },
                                              onKeyboardFinish: onKeyboardFinish, validationError: renameError, save: saveName, finish: onCommit)
                            .id(editSession.id).transition(.identity)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).frame(height: 17)
                if editSession != nil, let renameError {
                    SchemeRenameErrorText(error: renameError, compact: !showsEnabledLabel)
                } else {
                    Text(L10n.key(scheme.scope.title)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            if scheme.enabled || !showsEnabledLabel {
                Circle().fill(scheme.enabled ? Color.green : Color.clear)
                    .frame(width: 7, height: 7)
                    .accessibilityLabel(L10n.key(scheme.enabled ? "已启用" : "未启用"))
            }
            if showsEnabledLabel {
                Text(L10n.key(scheme.enabled ? "已启用" : "未启用"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(height: 36)
        .accessibilityHidden(editSession == nil)
        .overlay {
            if editSession == nil {
                let button = Button(action: onOpen) { Color.clear.contentShape(Rectangle()) }
                    .accessibilityLabel(scheme.displayName + "、" + L10n.key(scheme.scope.title) + "、" +
                                        L10n.key(scheme.enabled ? "已启用" : "未启用"))
                if let openProbeID { button.navigationProbe(openProbeID).buttonStyle(.plain) }
                else { button.buttonStyle(.plain) }
            }
        }
        .contentShape(Rectangle())
        .transaction {
            $0.animation = nil
            $0.disablesAnimations = true
        }
    }
}

@MainActor
struct SchemeApplicationIcon: View {
    let scope: RemoteScheme.Scope
    var body: some View {
        if let id = scope.bundleIdentifier, let image = ApplicationIconAsset.image(for: id) {
            Image(nsImage: image).resizable().interpolation(.high).scaledToFit()
        } else {
            Image(systemName: scope == .global ? "globe" : "app.fill")
                .resizable().scaledToFit().padding(3).foregroundStyle(.secondary)
        }
    }
}
