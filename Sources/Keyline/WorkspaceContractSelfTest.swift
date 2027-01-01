#if DEBUG
import AppKit
import KeylineHIDHelperInstall
import KeylineHIDProtocol
import SwiftUI

@MainActor
enum WorkspaceContractSelfTest {
    static func run() -> Bool {
        var checks = 0, failures = 0
        func check(_ value: @autoclosure () -> Bool, _ label: String) {
            checks += 1
            if !value() { failures += 1; FileHandle.standardError.write(Data("[WORKSPACE-TEST] FAIL \(label)\n".utf8)) }
        }
        func pixels(_ view: some View) -> Data? {
            let renderer = ImageRenderer(content: view.foregroundStyle(.black))
            return renderer.cgImage?.dataProvider?.data.map { $0 as Data }
        }
        func bindingTextMatches(_ title: String, fontIndex: Int, canRecord: Bool) -> Bool {
            let width: CGFloat = 370
            let actual = BindingValueText(title: title, recordingControl: canRecord ? ("Record", {}) : nil)
                .frame(width: 422)
            let expected = Text(title).font(BindingValueText.fonts[fontIndex])
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: width, height: BindingValueText.textHeight)
                .padding(.leading, BindingValueText.horizontalInset)
                .frame(width: 422, height: BindingValueText.height, alignment: .leading)
            guard let actualPixels = pixels(actual), let expectedPixels = pixels(expected) else { return false }
            return actualPixels == expectedPixels
        }
        func disclosureMatches(_ count: Int, _ expected: Bool, canRecord: Bool) -> Bool {
            let title = String(repeating: "W", count: count) + " End"
            let recording: (label: String, action: () -> Void)? = canRecord ? ("Record", {}) : nil
            let withoutAction = BindingValueText(title: title, recordingControl: recording)
            let withAction = BindingValueText(title: title, toggleDetails: {}, recordingControl: recording)
            guard let noIcon = pixels(withoutAction.frame(width: 422)),
                  let possibleIcon = pixels(withAction.frame(width: 422)) else { return false }
            return (noIcon != possibleIcon) == expected
        }
        for canRecord in [false, true] {
            check(bindingTextMatches("Esc", fontIndex: 0, canRecord: canRecord), "short binding keeps the largest font")
            check(bindingTextMatches(String(repeating: "W", count: 33) + "Tab", fontIndex: 0, canRecord: canRecord) &&
                  bindingTextMatches(String(repeating: "W", count: 34) + "Tab", fontIndex: 1, canRecord: canRecord),
                  "binding selects the largest font across a two-line width boundary")
            check(bindingTextMatches(String(repeating: "i", count: 125) + "Tab", fontIndex: 0, canRecord: canRecord) &&
                  bindingTextMatches(String(repeating: "W", count: 125) + "Tab", fontIndex: 2, canRecord: canRecord),
                  "equal-length labels use rendered width and overflow uses the two-line smallest font")
            check(disclosureMatches(48, false, canRecord: canRecord) && disclosureMatches(49, true, canRecord: canRecord),
                  "the reserved slot offers details only past the smallest font's two-line boundary")
        }
        let unknownCode = Int32(bitPattern: 0xE00002D7)
        let otherFailure = HIDOpenFailure.other(unknownCode)
        let outputIssueTitle = "fixture audio failure"
        func footer(_ capture: KeyboardCaptureStatus, helper: HelperFooterIssue? = nil,
                    bluetooth: Bool = true, connected: Bool = true, ble: Bool = true,
                    radio: BluetoothRadioState = .poweredOn, seen: Bool = true,
                    editing: Bool = false, issue: String? = nil, hasMapping: Bool = true) -> WorkspaceFooterState {
            WorkspaceFooterState.resolve(capture: capture, helper: helper, bluetoothGranted: bluetooth,
                transportConnected: connected, bleConnected: ble, bluetoothRadio: radio,
                hasSeenRemote: seen, editingKeyline: editing, audioIssue: issue, hasMapping: hasMapping)
        }
        check(footer(.permissionsMissing(.both), bluetooth: false, editing: true) == .permissions &&
              WorkspaceFooterState.permissions.title == "按键权限不足" &&
              WorkspaceFooterState.permissions.destination == .privacy &&
              WorkspaceFooterState.permissions.tone == .attention,
              "both missing keyboard permissions show the combined permission blocker in Permissions & Privacy")
        check(footer(.permissionsMissing(.accessibility)).title == "缺少辅助功能权限" &&
              footer(.permissionsMissing(.inputMonitoring)).title == "缺少输入监控权限" &&
              footer(.permissionsMissing(.accessibility)).destination == .privacy &&
              footer(.permissionsMissing(.inputMonitoring)).destination == .privacy,
              "single missing keyboard permissions keep their specific short copy")
        check(footer(.permissionsMissing(.both), helper: .notInstalled) == .coreSetup &&
              footer(.permissionsMissing(.accessibility), helper: .needsUpdate) == .coreSetup &&
              footer(.permissionsMissing(.inputMonitoring), helper: .approvalRequired) == .coreSetup &&
              WorkspaceFooterState.coreSetup.title == "需要完成按键接管设置" &&
              WorkspaceFooterState.coreSetup.destination == .privacy &&
              WorkspaceFooterState.coreSetup.tone == .attention,
              "helper issues and missing permissions merge into one setup prompt without hiding the helper state")
        for (issue, title) in [(HelperFooterIssue.notInstalled, "需要安装按键助手"),
                               (.needsRepair, "按键助手需要修复"),
                               (.needsUpdate, "按键助手需要更新"),
                               (.approvalRequired, "请在输入监控中允许按键助手")] {
            let state = footer(.ready, helper: issue)
            check(state == .helperIssue(issue) && state.title == title &&
                  state.destination == .privacy && state.tone == .attention && state.emphasized,
                  "helper-only footer state keeps its specific short prompt and privacy entry: \(title)")
        }
        check(footer(.hidOpenFailed(.helperUnavailable)) == .helperIssue(.needsRepair) &&
              footer(.hidOpenFailed(.helperApprovalRequired)) == .helperIssue(.approvalRequired) &&
              HelperFooterIssue.resolve(capture: .openFailed(.helperNotInstalled), installation: .notInstalled) == .notInstalled &&
              HelperFooterIssue.resolve(capture: .openFailed(.helperNeedsUpdate), installation: .current(version: "12509")) == .needsUpdate &&
              HelperFooterIssue.resolve(capture: .openFailed(.helperApprovalRequired), installation: .current(version: "12509")) == .approvalRequired &&
              HelperFooterIssue.resolve(capture: .waiting, installation: .current(version: "12509")) == nil,
              "raw helper capture/installation resolution is not masked by KeyboardCaptureStatus permissions")
        check(footer(.ready, bluetooth: false) == .bluetooth &&
              WorkspaceFooterState.bluetooth.title == "语音键需要蓝牙权限" &&
              WorkspaceFooterState.bluetooth.destination == .privacy &&
              WorkspaceFooterState.bluetooth.tone == .attention,
              "Bluetooth consent follows core blockers and links to Permissions & Privacy")
        check(footer(.permissionsMissing(.both), helper: .notInstalled, bluetooth: false) == .coreSetup &&
              footer(.ready, bluetooth: false, connected: false, radio: .poweredOff, seen: false) == .bluetooth,
              "core setup and Bluetooth permission precede connection and radio states")
        check(footer(.waitingForHID, connected: true) == .blank &&
              WorkspaceFooterState.blank.isBlank &&
              WorkspaceFooterState.blank.title.isEmpty &&
              WorkspaceFooterState.blank.localizedTitle.isEmpty &&
              WorkspaceFooterState.blank.symbol.isEmpty &&
              WorkspaceFooterState.blank.destination == nil &&
              WorkspaceFooterState.blank.tone == .neutral &&
              !WorkspaceFooterState.blank.emphasized,
              "connected BLE awaiting HID capture resolves to a blank silent footer state without copy or entry")
        check(footer(.waitingForHID, connected: true, ble: false, editing: true,
                     issue: outputIssueTitle, hasMapping: false) == .blank &&
              footer(.waitingForHID, helper: .notInstalled, connected: true) == .helperIssue(.notInstalled) &&
              footer(.waitingForHID, bluetooth: false, connected: true) == .bluetooth,
              "blank transition stays after core and Bluetooth blockers and before voice, audio and normal context")
        check(footer(.waitingForHID, connected: false, radio: .poweredOff, seen: false) == .bluetoothOff &&
              WorkspaceFooterState.bluetoothOff.title == "蓝牙已关闭" &&
              WorkspaceFooterState.bluetoothOff.destination == .devices &&
              WorkspaceFooterState.bluetoothOff.tone == .attention,
              "powered-off Bluetooth shows its own device entry before remote discovery")
        check(footer(.waitingForHID, connected: false, radio: .unsupported, seen: true) == .bluetoothUnsupported &&
              WorkspaceFooterState.bluetoothUnsupported.title == "蓝牙不可用" &&
              WorkspaceFooterState.bluetoothUnsupported.destination == .devices,
              "unsupported Bluetooth shows its own short copy and device entry")
        check(footer(.waitingForHID, connected: false, radio: .poweredOn, seen: false) == .noRemoteDetected &&
              WorkspaceFooterState.noRemoteDetected.title == "未检测到遥控器" &&
              WorkspaceFooterState.noRemoteDetected.destination == .devices &&
              WorkspaceFooterState.noRemoteDetected.tone == .neutral,
              "authorized Bluetooth with no discovered or cached remote reports not detected")
        check(footer(.waitingForHID, connected: false, radio: .unknown, seen: true) == .disconnected &&
              WorkspaceFooterState.disconnected.title == "等待遥控器连接" &&
              WorkspaceFooterState.disconnected.tone == .neutral &&
              WorkspaceFooterState.disconnected.destination == .devices,
              "a previously seen remote that is disconnected keeps neutral waiting copy")
        check(footer(.ready, ble: false) == .voiceDisconnected &&
              WorkspaceFooterState.voiceDisconnected.title == "普通按键可用，语音键未连接" &&
              WorkspaceFooterState.voiceDisconnected.tone == .attention &&
              WorkspaceFooterState.voiceDisconnected.emphasized &&
              WorkspaceFooterState.voiceDisconnected.destination == .devices,
              "HID alone cannot conceal loss of BLE voice control")
        check(footer(.ready, ble: false, issue: "audio failure") == .voiceNotReady &&
              WorkspaceFooterState.voiceNotReady.title == "遥控器语音尚未就绪" &&
              WorkspaceFooterState.voiceNotReady.tone == .attention &&
              WorkspaceFooterState.voiceNotReady.destination == .devices,
              "BLE loss and audio trouble merge into one remote-voice prompt")
        check(footer(.ready, ble: false, editing: true, hasMapping: false) == .voiceDisconnected &&
              footer(.ready, ble: false, hasMapping: false) == .voiceDisconnected,
              "connection and voice blockers take precedence over paused editing and missing mappings")
        let outputIssue = WorkspaceFooterState.audioIssue("fixture audio failure")
        check(footer(.ready, editing: true, issue: outputIssue.title) == outputIssue &&
              outputIssue.tone == .attention && outputIssue.destination == .devices &&
              footer(.ready, ble: true, issue: outputIssue.title) == outputIssue,
              "audio-only trouble keeps its specific short copy and device entry")
        check(footer(.ready) == .mappingAvailable &&
              footer(.ready, editing: true) == .pausedInKeyline &&
              footer(.ready, hasMapping: false) == .noMapping,
              "normal contexts keep pause, no-mapping and ready resolution")
        check(WorkspaceFooterState.mappingAvailable.tone == .ready &&
              !WorkspaceFooterState.pausedInKeyline.emphasized &&
              WorkspaceFooterState.pausedInKeyline.tone == .neutral &&
              WorkspaceFooterState.noMapping.destination == nil &&
              WorkspaceFooterState.pausedInKeyline.destination == nil,
              "ready is green; pause/no-mapping are neutral without page buttons")
        check(footer(.ready, bluetooth: false, ble: false, issue: outputIssue.title) == .bluetooth,
              "Bluetooth permission blocker precedes voice and audio blockers")
        let nonHelperFailures: [(HIDOpenFailure, WorkspaceFooterState.Destination?)] = [
            (.notPrivileged, .privacy),
            (.notPermitted, .privacy),
            (.exclusiveAccess, .devices),
            (otherFailure, nil)
        ]
        for (failure, destination) in nonHelperFailures {
            let state = footer(.hidOpenFailed(failure), bluetooth: false)
            check(state == .captureFailed(failure) && state.tone == .failure &&
                  state.emphasized && state.destination == destination,
                  "real HID capture failure \(failure.label) keeps failure tone and only a genuinely actionable page entry")
        }
        check(footer(.hidOpenFailed(.notPermitted), issue: outputIssue.title) == .captureFailed(.notPermitted) &&
              footer(.hidOpenFailed(.notPrivileged), issue: outputIssue.title) == .captureFailed(.notPrivileged) &&
              footer(.ready, bluetooth: false, issue: outputIssue.title) == .bluetooth,
              "capture and permission blockers take precedence over optional audio")
        let helperControlCases: [(HIDCaptureState, HIDHelperInstallationStatus?, HelperControlState, String, String, HelperControlAction)] = [
            (.waiting, .notInstalled, .notInstalled, "未安装", "安装", .install),
            (.waiting, .current(version: "12509"), .installed, "已安装", "卸载", .uninstall),
            (.captured, .outdated(installed: "12509", expected: HIDHelperConstants.helperVersion), .needsUpdate, "需更新", "更新", .update),
            (.waiting, .incomplete, .needsRepair, "需修复", "修复", .repair),
            (.waiting, .invalidSignature, .needsRepair, "需修复", "修复", .repair),
            (.openFailed(.helperNotInstalled), .current(version: "12509"), .notInstalled, "未安装", "安装", .install),
            (.openFailed(.helperNeedsUpdate), .current(version: "12509"), .needsUpdate, "需更新", "更新", .update),
            (.openFailed(.helperUnavailable), .current(version: "12509"), .needsRepair, "需修复", "修复", .repair),
            (.openFailed(.helperNeedsReinstall), .current(version: "12509"), .needsRepair, "需修复", "修复", .repair),
            (.openFailed(.helperApprovalRequired), .current(version: "12509"), .installed, "已安装", "卸载", .uninstall),
            (.waiting, nil, .installed, "已安装", "卸载", .uninstall)
        ]
        for (capture, installation, expected, status, title, action) in helperControlCases {
            let resolved = HelperControlState.resolve(capture: capture, installation: installation)
            check(resolved == expected && resolved.statusKey == status &&
                  resolved.actionTitleKey == title && resolved.action == action,
                  "helper settings control maps \(capture) / \(String(describing: installation)) to one status and action")
        }
        check(!HelperControlState.notInstalled.offersSecondaryUninstall &&
              !HelperControlState.installed.offersSecondaryUninstall &&
              HelperControlState.needsRepair.offersSecondaryUninstall &&
              HelperControlState.needsUpdate.offersSecondaryUninstall,
              "non-current abnormal helper states expose the secondary uninstall path")
        check(PrivacySettingsLayout.groupTitle == "按键与连接" &&
              PrivacySettingsLayout.audioGroupTitle == "音频接入" &&
              PrivacySettingsLayout.audioTitle == "遥控器音频" &&
              PrivacySettingsLayout.audioDetail == "遥控器语音输入需要音频驱动" &&
              PrivacySettingsLayout.audioSymbol == "mic" &&
              PrivacySettingsLayout.rows.count == PrivacySettingsLayout.rowsCount &&
              PrivacySettingsLayout.rows.map(\.id) == [.helper, .accessibility, .inputMonitoring, .bluetooth] &&
              PrivacySettingsLayout.rows.map(\.title) == ["按键助手", "辅助功能", "输入监控", "蓝牙"] &&
              PrivacySettingsLayout.rows.map(\.detail) == [
                "接管遥控器按键", "发送映射后的快捷键", "读取输入与录入快捷键", "连接遥控器的控制及音频通道"
              ] &&
              PrivacySettingsLayout.row(.helper).kind == nil &&
              PrivacySettingsLayout.row(.accessibility).kind == .accessibility &&
              PrivacySettingsLayout.row(.inputMonitoring).kind == .inputMonitoring &&
              PrivacySettingsLayout.row(.bluetooth).kind == .bluetooth,
              "privacy page exposes one fixed four-row required group followed by the independent audio group")
        func presentation(capture: KeyboardCaptureStatus = .ready,
                          helper: HelperFooterIssue? = nil,
                          bluetooth: Bool = true, connected: Bool = true,
                          radio: BluetoothRadioState = .poweredOn,
                          seen: Bool = true) -> RemoteConnectionPresentation {
            RemoteConnectionPresentation.resolve(capture: capture, helper: helper,
                bluetoothGranted: bluetooth, connected: connected,
                bluetoothRadio: radio, hasSeenRemote: seen)
        }
        let readyCard = presentation()
        check(readyCard.connected && readyCard.statusKey == "遥控器已连接" &&
              readyCard.issueKey == nil && readyCard.pairingHintKey == nil &&
              readyCard.action == .bluetoothSettings && readyCard.action.titleKey == "蓝牙设置…",
              "connected ready remote card uses green connected status with Bluetooth settings")
        let helperCard = presentation(capture: .waitingForHID, helper: .notInstalled)
        check(helperCard.connected && helperCard.statusKey == "遥控器已连接" &&
              helperCard.issueKey == "需要安装按键助手" &&
              helperCard.action == .privacy && helperCard.action.titleKey == "权限与隐私",
              "connected HID with helper not ready keeps connected status plus helper short copy and privacy entry")
        let waitingCard = presentation(capture: .waitingForHID, connected: true)
        check(waitingCard.connected && waitingCard.issueKey == "等待按键接管" &&
              waitingCard.action == .privacy,
              "connected remote waiting for HID capture shows waiting copy and privacy entry")
        let unauthorizedCard = presentation(capture: .waitingForHID, bluetooth: false, connected: false)
        check(!unauthorizedCard.connected && unauthorizedCard.statusKey == "未连接" &&
              unauthorizedCard.issueKey == nil && unauthorizedCard.pairingHintKey == nil &&
              unauthorizedCard.action == .privacy,
              "unauthorized Bluetooth remote card shows disconnected and Permissions & Privacy")
        let unseenCard = presentation(capture: .waitingForHID, connected: false, seen: false)
        check(!unseenCard.connected && unseenCard.statusKey == "未连接" &&
              unseenCard.issueKey == nil &&
              unseenCard.pairingHintKey == "请确认遥控器已开机，并在蓝牙设置中完成配对" &&
              unseenCard.action == .bluetoothSettings,
              "authorized Bluetooth with no discovered or cached remote shows pairing guidance")
        let seenCard = presentation(capture: .waitingForHID, connected: false, seen: true)
        check(!seenCard.connected && seenCard.statusKey == "未连接" &&
              seenCard.pairingHintKey == nil && seenCard.action == .bluetoothSettings,
              "previously seen disconnected remote omits pairing guidance and keeps Bluetooth settings")
        let offCard = presentation(capture: .waitingForHID, connected: false, radio: .poweredOff)
        let unsupportedCard = presentation(capture: .waitingForHID, connected: false, radio: .unsupported)
        check(offCard.issueKey == "蓝牙已关闭" && offCard.pairingHintKey == nil &&
              offCard.action == .bluetoothSettings &&
              unsupportedCard.issueKey == "蓝牙不可用" && unsupportedCard.action == .bluetoothSettings,
              "off or unsupported Bluetooth remote card still guides to Bluetooth settings")
        let failureCases: [(HIDOpenFailure, String, String)] = [
            (.notPrivileged,
             "HID 接管失败：系统不允许独占键盘类遥控器",
             "notPrivileged"),
            (.notPermitted,
             "输入监控未生效，请在系统设置重新添加并允许 Keyline.app",
             "notPermitted"),
            (.exclusiveAccess,
             "遥控器 HID 已被占用，请关闭其他 Keyline 或占用程序后重试",
             "exclusiveAccess"),
            (.helperUnavailable,
             "按键助手需要修复",
             "helperUnavailable"),
            (.helperApprovalRequired,
             "请在输入监控中允许按键助手",
             "helperApprovalRequired"),
            (.helperNotInstalled,
             "需要安装按键助手",
             "helperNotInstalled"),
            (.helperNeedsReinstall,
             "按键助手需要修复",
             "helperNeedsReinstall"),
            (.helperNeedsUpdate,
             "按键助手需要更新",
             "helperNeedsUpdate"),
            (otherFailure, "HID 接管失败", "other")
        ]
        let forbiddenCopy = ["请反馈", "更新 Keyline", "移除旧条目", "通常是另一个", "ad-hoc"]
        for (failure, key, label) in failureCases {
            let status = KeyboardCaptureStatus.hidOpenFailed(failure)
            let footerState = WorkspaceFooterState.captureFailed(failure)
            let expectedTone: WorkspaceFooterState.Tone = failure.isHelperRelated ? .attention : .failure
            if failure.isHelperRelated {
                let expectedIssue: HelperFooterIssue
                switch failure {
                case .helperNotInstalled: expectedIssue = .notInstalled
                case .helperNeedsUpdate: expectedIssue = .needsUpdate
                case .helperApprovalRequired: expectedIssue = .approvalRequired
                default: expectedIssue = .needsRepair
                }
                let resolved = footer(status)
                check(resolved == .helperIssue(expectedIssue) && resolved.tone == expectedTone &&
                      resolved.emphasized && resolved.destination == .privacy && resolved.title == key,
                      "\(label) helper prompt keeps attention tone, short copy and privacy entry")
            } else {
                check(footer(status) == footerState && footerState.tone == expectedTone && footerState.emphasized &&
                      footerState.destination == (failure == .exclusiveAccess ? .devices : failure == .other(unknownCode) ? nil : .privacy),
                      "\(label) real capture failure keeps failure tone and actionable page entry")
            }
            check(footerState.title == key && status.messageKey == key,
                  "\(label) failure maps to its own short message key")
            check(status.badgeMessageKey(connected: false) == key &&
                  status.badgeMessageKey(connected: true) == key,
                  "\(label) failure is visible in the badge with its message key")
            let expectedMessage: String
            if case .other = failure {
                expectedMessage = "\(L10n.key(key)) (0xE00002D7)"
            } else {
                expectedMessage = L10n.key(key)
            }
            check(status.badgeLocalizedMessage(connected: false) == expectedMessage &&
                  footerState.localizedTitle == expectedMessage,
                  "\(label) failure uses localized short message text")
            check(!forbiddenCopy.contains { failure.messageKey.contains($0) || failure.localizedMessage.contains($0) },
                  "\(label) short copy has no redundant feedback/help reminder")
            if case .other(let code) = failure {
                check(failure.label == label && failure.hexCode == "0xE00002D7" &&
                      code == unknownCode &&
                      failure.localizedMessage == "\(L10n.key(key)) (0xE00002D7)" &&
                      status.badgeLocalizedMessage(connected: true) == "\(L10n.key(key)) (0xE00002D7)",
                      "other failure keeps generic text plus hex error code")
            } else {
                check(failure.label == label && failure.result != kIOReturnSuccess &&
                      failure.requiresOtherKeylineCheck == (failure == .exclusiveAccess),
                      "\(label) preserves decoded label and occupancy hint")
            }
        }
        check(KeyboardCaptureStatus(permissions: RuntimePermissionState(accessibility: true, inputMonitoring: true),
                                    capture: .captured) == .ready &&
              KeyboardCaptureStatus(permissions: RuntimePermissionState(accessibility: true, inputMonitoring: true),
                                    capture: .openFailed(.notPermitted)) == .hidOpenFailed(.notPermitted) &&
              KeyboardCaptureStatus(permissions: RuntimePermissionState(accessibility: true, inputMonitoring: true),
                                    capture: .waiting) == .waitingForHID,
              "capture success and waiting never become a failure")
        check(KeyboardCaptureStatus.ready.messageKey == nil && KeyboardCaptureStatus.ready.localizedMessage == nil &&
              KeyboardCaptureStatus.ready.badgeLocalizedMessage(connected: true) == nil,
              "success path shows no capture-failure copy")
        for remote in SupportedRemoteID.allCases {
            let artwork = RemoteArtwork.layout(for: remote)
            check(Set(artwork.keys.map(\.id)) == Set(RemoteProfiles.buttons(for: remote).map(\.id)), "all physical buttons have vector regions")
            check(artwork.keys.count == (remote == .chromecast ? 15 : 17), "one region per physical button")
            for key in artwork.keys {
                check(key.outline.contains(key.center), "button center selects its own vector region: \(remote.rawValue).\(key.id)")
                check(artwork.keys.filter { $0.outline.contains(key.center) }.count == 1, "button center does not select a neighbor")
            }
        }
        let suite = "local.keyline.workspace-test.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RemoteSchemeStore(defaults: defaults)
        let global = store.global!.id, codex = store.schemes.first { $0.preset == .codex }!.id
        let bundle = "com.openai.codex"
        check(store.update(global) { $0.enabled = true }, "enable global fixture")
        check(store.update(codex) { $0.enabled = true }, "enable app fixture before testing local priority")
        for (button, flags) in [("0E", CGEventFlags([.maskControl, .maskShift])), ("0F", .maskControl)] {
            let binding = SchemeBinding.shortcut(ShortcutRecordingSupport.make(keyCode: 48, flags: flags))
            check(store.setBinding(binding, button: button, remote: .chromecast, scheme: global), "set global Tab fixture")
            check(store.setBinding(.disabled, button: button, remote: .chromecast, scheme: codex), "explicit local disabled")
            check(store.resolve(remote: .chromecast, button: button, bundleIdentifier: bundle) == .disabled, "local disabled must not fall through to global Tab")
            check(store.setBinding(.inherit, button: button, remote: .chromecast, scheme: codex), "user explicitly selects inherit")
            check(store.resolve(remote: .chromecast, button: button, bundleIdentifier: bundle) == .shortcut(ShortcutRecordingSupport.make(keyCode: 48, flags: flags)), "explicit inherit resolves exact Tab combination")
        }
        let fn = ShortcutRecordingSupport.make(keyCode: 63, flags: [])
        let draft = SchemeBindingDraft(.shortcut(fn))
        check(draft.value == .shortcut(fn) && draft.canCommit, "valid first Fn draft does not depend on optional recording backend or legacy trigger mode")
        var empty = SchemeBindingDraft(.disabled); empty.kind = .custom
        check(!empty.canCommit, "empty custom binding cannot commit")
        check(store.setBinding(.shortcut(fn), button: "voice", remote: .chromecast, scheme: codex), "microphone button saves ordinary shortcut")
        let copied = store.duplicate(codex)!
        check(store.scheme(copied)?.bindings == store.scheme(codex)?.bindings, "duplication preserves keyboard bindings")
        check(store.scheme(copied)?.enabled == false, "duplication starts disabled")
        let beforeScope = store.scheme(codex)!
        check(store.associateApplication(codex, bundleIdentifier: "example.editor", name: "Editor"), "explicit association updates application")
        check(store.scheme(codex)?.bindings == beforeScope.bindings && store.scheme(codex)?.enabled == beforeScope.enabled && store.scheme(codex)?.name == beforeScope.name, "association preserves bindings, name and enabled state")
        check(!store.associateApplication(global, bundleIdentifier: "example.editor", name: "Editor"), "global profile cannot become an app profile")
        store.dismissError()
        check(store.update(copied) { $0.enabled = true }, "enable nonconflicting copy")
        check(!store.associateApplication(codex, bundleIdentifier: bundle, name: "Codex"), "association conflict rejected, never replaces another enabled profile")
        store.dismissError()
        check(store.scheme(codex)?.scope.bundleIdentifier == "example.editor", "failed association leaves original scope")
        check(store.reset(codex), "reset preset")
        check(store.scheme(codex)?.scope.bundleIdentifier == "example.editor" && store.scheme(codex)?.enabled == true, "reset retains scope and enabled state")
        check(store.setBinding(.shortcut(fn), button: "voice", remote: .chromecast, scheme: codex), "keyboard binding for export fixture")
        do {
            let data = try store.exportScheme(codex)
            let decoded = try JSONSerialization.jsonObject(with: data) as! [String: Any]
            check(decoded["version"] as? Int == 4 && decoded["selectedDefaultID"] == nil, "v4 transfer omits local selection")
            let preview = try RemoteSchemeStore.previewImport(data)
            check(preview[0].binding("voice", remote: .chromecast) == .shortcut(fn) && !preview[0].enabled, "import preserves keyboard binding but keeps profile disabled")
            let reloaded = RemoteSchemeStore(defaults: defaults)
            check(reloaded.schemes == store.schemes, "library persisted roundtrip")
        } catch { check(false, "archive roundtrip: \(error)") }
        check(store.clear(codex) && store.scheme(codex)?.binding("voice", remote: .chromecast) == .disabled, "clear removes bindings")
        check(store.undo() && store.scheme(codex)?.binding("voice", remote: .chromecast) == .shortcut(fn), "undo restores the whole mapping transaction")
        // The actual app package -> metadata -> draft title -> store creation chain.
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent("Keyline-App-Selection-\(UUID())")
        defer { try? FileManager.default.removeItem(at: fixture) }
        do {
            let app = fixture.appendingPathComponent("Reader's Editor.app")
            let contents = app.appendingPathComponent("Contents")
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            let archive = fixture.appendingPathComponent("Exported Scheme.json")
            let beforeImport = store.schemes
            let importRevision = store.revision
            try store.exportScheme(codex).write(to: archive)
            check(store.importFile(archive) == .addsApplicationSchemes && store.revision == importRevision + 1,
                  "one file selection imports the archive immediately")
            check(store.schemes.count == beforeImport.count + 1 && store.schemes.last?.enabled == false,
                  "file import appends a disabled scheme and preserves the existing schemes")
            check(store.undo() && store.schemes == beforeImport, "one undo restores the library after file import")
            let beforeDefaultImport = store.schemes
            let originalDefault = store.global
            let expectedCopyName = store.availableName(base: store.scheme(global)!.displayName, suffix: L10n.key("副本"))
            try store.exportScheme(global).write(to: archive)
            if case let .addsDefaultCopy(id) = store.importFile(archive) {
                let imported = store.scheme(id)
                check(imported?.isGlobal == true && imported?.enabled == false &&
                      imported?.name == expectedCopyName && imported?.bindings == store.scheme(global)?.bindings &&
                      store.global == originalDefault && store.schemes.count == beforeDefaultImport.count + 1 &&
                      Array(store.schemes.dropLast()) == beforeDefaultImport,
                      "global file adds a disabled default copy without changing existing schemes")
                check(store.undo() && store.schemes == beforeDefaultImport,
                      "undo restores the library after a default copy import")
            } else { check(false, "global file reports the added default copy that needs recovery") }
            try Data("invalid JSON".utf8).write(to: archive)
            let beforeFailedImport = store.revision
            check(store.importFile(archive) == nil && store.error != nil, "invalid file returns an import error")
            check(store.schemes == beforeImport && store.revision == beforeFailedImport,
                  "invalid file leaves the scheme library unchanged")
            store.dismissError()
            try Data(repeating: 32, count: SchemeArchiveCodec.maximumTransferSize + 1).write(to: archive)
            check(store.importFile(archive) == nil && store.error?.contains("512 KB") == true
                  && store.revision == beforeFailedImport, "oversized file is rejected before importing")
            store.dismissError()
            let info: [String: String] = ["CFBundleIdentifier": "example.fixture.editor", "CFBundleName": "Fixture Editor", "CFBundlePackageType": "APPL"]
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
            let selected = ApplicationSelection.read(app)
            check(selected?.bundleIdentifier == "example.fixture.editor", "read .app package directory metadata")
            let title = ApplicationSelection.schemeName(appName: selected?.name ?? "")
            check(title == "Fixture Editor", "selected app supplies the initial scheme title")
            if let selected {
                let before = store.schemes
                var importer = ApplicationSchemeImport()
                if let id = importer.save(selected, name: title, store: store) {
                    check(store.scheme(id)?.enabled == false && store.scheme(id)?.scope.bundleIdentifier == selected.bundleIdentifier && store.scheme(id)?.bindings.isEmpty == true, "app selection automatically persists disabled bound scheme")
                    check(store.schemes.count == before.count + 1 && before.allSatisfy { store.scheme($0.id) == $0 }, "automatic import never removes or replaces an existing scheme")
                    check(importer.save(selected, name: title, store: store) == id && store.schemes.count == before.count + 1, "repeated selection delivery never creates a duplicate")
                    check(store.setBinding(.disabled, button: "03", remote: .chromecast, scheme: id) &&
                          store.scheme(id)?.binding("03", remote: .chromecast) == .disabled &&
                          store.scheme(id)?.binding("04", remote: .chromecast) == .inherit,
                          "new application scheme accepts independent edits and retains inheritance for untouched buttons")
                    let reloaded = RemoteSchemeStore(defaults: defaults)
                    check(reloaded.scheme(id) == store.scheme(id), "import persisted without any extra save action")
                    check(!store.delete(global) && store.scheme(global) != nil, "global cannot be deleted from management")
                    store.dismissError()
                    check(store.delete(id) && store.scheme(id) == nil, "explicit deletion removes only requested scheme")
                    check(store.undo() && store.scheme(id) != nil, "manual deletion can be undone")
                } else { check(false, "selected app must create a scheme") }
            } else { check(false, "application metadata required") }
            let longTitle = ApplicationSelection.schemeName(appName: String(repeating: "中", count: 200))
            check(longTitle.count == 24 && longTitle.hasSuffix("…"), "long automatic title remains compact")
            check(ApplicationSelection.read(contents) == nil, "reject non-application folder")
            let panel = NSOpenPanel(); ApplicationSelection.configure(panel)
            check(panel.canChooseFiles && !panel.canChooseDirectories && !panel.treatsFilePackagesAsDirectories, "open panel selects .app as a package, not its contents")
            check(InstalledApplicationCatalog.defaultRoots.contains { $0.path == "/System/Cryptexes/App/System/Applications" }, "catalog searches actual system application directory, not only hidden Safari alias")
            let catalog = InstalledApplicationCatalog.scan(roots: [fixture], additional: [app])
            check(catalog.count == 1 && catalog.first?.bundleIdentifier == selected?.bundleIdentifier, "application catalog reads actual packages and deduplicates same identifier")
            check(catalog.first?.url == selected?.url && catalog.first?.name == "Fixture Editor", "list selection retains exact discovered URL and real display name")
            let choices = ShortcutChoiceGroup.groups().flatMap(\.choices)
            check(choices.count > 40 && choices == ShortcutChoiceGroup.groups().flatMap(\.choices), "bounded chooser retains all keys for ordinary and microphone buttons")
        } catch { check(false, "application selection fixture: \(error)") }
        do {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            func config(_ name: String) throws {
                try PropertyListSerialization.data(fromPropertyList: ["weChatQRCodeFile": name], format: .xml, options: 0).write(to: directory.appendingPathComponent("Donation.plist"))
            }
            check(DonationResources.qrCodeURL(in: directory) == nil, "donation missing config has no fabricated QR")
            try config("")
            check(DonationResources.qrCodeURL(in: directory) == nil, "donation intentionally unconfigured shows placeholder")
            try config("../outside.png")
            check(DonationResources.qrCodeURL(in: directory) == nil, "donation rejects paths outside bundled directory")
            let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            try bitmap.representation(using: .png, properties: [:])!.write(to: directory.appendingPathComponent("fixture.png"))
            try config("fixture.png")
            check(DonationResources.qrCodeURL(in: directory)?.lastPathComponent == "fixture.png", "donation accepts explicitly configured valid local image")
            try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("linked.png"), withDestinationURL: directory.appendingPathComponent("fixture.png"))
            try config("linked.png")
            check(DonationResources.qrCodeURL(in: directory) == nil, "donation rejects symbolic-link images")
            try Data("not an image".utf8).write(to: directory.appendingPathComponent("invalid.png"))
            try config("invalid.png")
            check(DonationResources.qrCodeURL(in: directory) == nil, "donation rejects corrupt image data")
        } catch { check(false, "donation resource fixture: \(error)") }
        check(SchemeManagementPage.allCases.count == 3, "management owns persistent list create and import navigation")
        let console = ConsoleViewModel()
        console.chromecastCapture = .openFailed(.notPermitted)
        console.accessibilityGranted = false; console.inputMonitoringGranted = false
        check(console.keyboardCaptureStatus(for: .chromecast) == .permissionsMissing(.both), "both ineffective grants take precedence over capture status")
        console.accessibilityGranted = true
        check(console.keyboardCaptureStatus(for: .chromecast) == .permissionsMissing(.inputMonitoring), "missing Input Monitoring is reported independently")
        console.accessibilityGranted = false; console.inputMonitoringGranted = true
        check(console.keyboardCaptureStatus(for: .chromecast) == .permissionsMissing(.accessibility), "missing Accessibility is reported independently")
        console.accessibilityGranted = true
        for failure in [HIDOpenFailure.notPrivileged, .notPermitted, .exclusiveAccess,
                        .helperUnavailable, .helperApprovalRequired, .helperNotInstalled,
                        .helperNeedsReinstall, .helperNeedsUpdate, otherFailure] {
            console.chromecastCapture = .openFailed(failure)
            check(console.keyboardCaptureStatus(for: .chromecast) == .hidOpenFailed(failure),
                  "manager open failure carries the \(failure.label) reason to the console")
        }
        console.chromecastCapture = .captured
        check(console.keyboardCaptureStatus(for: .chromecast) == .ready, "confirmed capture clears the blocker")
        console.chromecastConnected = true
        console.chromecastBLEConnected = false
        console.bluetoothGranted = true
        console.remoteInputEnabled = false
        check(WorkspaceFooterState.resolve(capture: console.keyboardCaptureStatus(for: .chromecast),
              helper: console.helperFooterIssue,
              bluetoothGranted: console.bluetoothGranted, transportConnected: console.chromecastConnected,
              bleConnected: console.chromecastBLEConnected,
              bluetoothRadio: console.bluetoothRadioState, hasSeenRemote: console.hasSeenRemote,
              editingKeyline: false, audioIssue: console.audioIssue, hasMapping: true) == .voiceDisconnected,
              "real console HID/aggregate connected must not conceal BLE loss with audio disabled")
        check(KeyboardCaptureStatus.hidOpenFailed(otherFailure).badgeMessageKey(connected: false) == "HID 接管失败", "disconnected badge still exposes an actual capture failure")
        check(KeyboardCaptureStatus.hidOpenFailed(.notPrivileged).badgeMessageKey(connected: false) == "HID 接管失败：系统不允许独占键盘类遥控器", "disconnected badge exposes the short privilege failure reason")
        check(KeyboardCaptureStatus.hidOpenFailed(.notPermitted).badgeMessageKey(connected: false) == "输入监控未生效，请在系统设置重新添加并允许 Keyline.app", "disconnected badge exposes the specific capture failure reason")
        check(KeyboardCaptureStatus.permissionsMissing(.both).badgeMessageKey(connected: false) != nil, "disconnected badge still exposes missing permissions")
        check(KeyboardCaptureStatus.waitingForHID.badgeMessageKey(connected: false) == nil, "ordinary disconnected device does not show waiting noise")
        let target = NSObject()
        let actions = ["open", "login", "settings", "about", "quit"].map { NSSelectorFromString($0) }
        let statusMenu = StatusMenu.make(target: target, login: actions[1],
            settings: actions[2], about: actions[3], quit: actions[4])
        let button = NSButton(frame: .zero)
        StatusMenu.configure(button: button, target: target, action: actions[0])
        check(button.target === target && button.action == actions[0], "status button action is wired to controller")
        check(StatusMenu.clickAction(for: .leftMouseUp) == .openWindow && StatusMenu.clickAction(for: nil) == .openWindow, "left click and accessibility activation open workspace")
        check(StatusMenu.clickAction(for: .rightMouseUp) == .showMenu, "right click opens secondary menu")
        let openConfiguration = StatusMenu.workspaceOpenConfiguration()
        check(openConfiguration.activates && !openConfiguration.hides && !openConfiguration.hidesOthers,
              "explicit status open requests foreground without hiding other applications")
        check(!openConfiguration.createsNewApplicationInstance && !openConfiguration.allowsRunningApplicationSubstitution,
              "explicit status open reuses the current installation instead of a different copy")
        check(!openConfiguration.addsToRecentItems, "status open does not add recent-items noise")
        let missingBundle = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("keyline-missing-\(UUID().uuidString).app")
        check(StatusMenu.workspaceOpenTarget(bundleURL: missingBundle) == .inProcess,
              "missing bundle path falls back to in-process presentation")
        let fixtureBundle = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("keyline-fixture-\(UUID().uuidString).app")
        do {
            try FileManager.default.createDirectory(at: fixtureBundle, withIntermediateDirectories: false)
        } catch { check(false, "bundle fixture directory: \(error)") }
        defer { try? FileManager.default.removeItem(at: fixtureBundle) }
        check(StatusMenu.workspaceOpenTarget(bundleURL: fixtureBundle) == .systemOpen,
              "existing bundle path keeps system open path")
        var missingSystemOpens = 0, missingActivations = 0
        StatusMenu.openWorkspace(bundleURL: missingBundle,
            systemOpen: { _, _, _ in missingSystemOpens += 1 },
            activateInProcess: { missingActivations += 1 })
        check(missingSystemOpens == 0 && missingActivations == 1,
              "missing bundle skips native open and activates retained window in process")
        var existingSystemOpens = 0, existingActivations = 0
        StatusMenu.openWorkspace(bundleURL: fixtureBundle,
            systemOpen: { url, configuration, completion in
                existingSystemOpens += 1
                check(url == fixtureBundle && configuration.activates && !configuration.createsNewApplicationInstance,
                      "existing bundle system open receives retained URL and open configuration")
                completion(nil, nil)
            },
            activateInProcess: { existingActivations += 1 })
        check(existingSystemOpens == 1 && existingActivations == 0,
              "existing bundle still opens through system without in-process activation")
        var failedSystemOpens = 0, failedActivations = 0
        StatusMenu.openWorkspace(bundleURL: fixtureBundle,
            systemOpen: { _, _, completion in
                failedSystemOpens += 1
                completion(nil, NSError(domain: NSCocoaErrorDomain, code: NSFileNoSuchFileError))
            },
            activateInProcess: { failedActivations += 1 })
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        check(failedSystemOpens == 1 && failedActivations == 1,
              "failed system open falls back to activating retained window")
        let destinations = statusMenu.menu.items.filter { !$0.isSeparatorItem }
        check(destinations.count == 4, "right-click menu has four destinations")
        check(destinations.map(\.action) == Array(actions.dropFirst()), "menu order login settings about quit")
        check(destinations.allSatisfy { $0.submenu == nil }, "right-click menu has no language submenu")
        let info = destinations.first { $0.action == actions[3] }
        let settings = destinations.first { $0.action == actions[2] }
        check(KeylineReleasePage.url.absoluteString == "https://software.liruidi.top/#keyline-title",
              "update opens the Keyline section of the public download page")
        check(info?.title == L10n.key("关于…"), "right-click information destination is named About")
        check(info?.image != nil && settings?.image != nil && info?.image?.size == settings?.image?.size, "information and settings use aligned native icons")
        check(settings?.keyEquivalent == "," && destinations.last?.keyEquivalent == "q", "settings and quit retain native keyboard equivalents")
        check(destinations.allSatisfy { $0.target === target }, "menu actions wired to controller, not inert labels")
        FileHandle.standardOutput.write(Data("[WORKSPACE-TEST] \(checks - failures)/\(checks); isolated repository and drafts; no production preferences or devices changed\n".utf8))
        return failures == 0
    }
    static func localizedBundle() -> Bool {
        let prior = AppLanguage.previewLanguage
        defer { AppLanguage.previewLanguage = prior }
        let suite = "local.keyline.localized-load-failure.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = Data(#"{"version":99}"#.utf8)
        defaults.set(source, forKey: RemoteSchemeStore.storageKey)
        let unreadable = RemoteSchemeStore(defaults: defaults, preferenceDomain: suite)
        unreadable.dismissError()
        var passed = true
        for (language, expected) in [(AppLanguage.english, "Devices & Audio"), (.simplifiedChinese, "设备与音频"), (.traditionalChinese, "設備與音頻")] {
            AppLanguage.previewLanguage = language
            let target = NSObject()
            let action = NSSelectorFromString("fixture")
            let menu = StatusMenu.make(target: target, login: action, settings: action, about: action, quit: action)
            let expectedMenu = language == .english ? "Launch at login" : "登录时启动"
            let localizedMenu = language == .traditionalChinese ? "登錄時啓動" : expectedMenu
            if menu.login.title != localizedMenu {
                passed = false
                FileHandle.standardError.write(Data("[LOCALIZATION-TEST] FAIL menu language \(language.rawValue)\n".utf8))
            }
            let expectedAbout = language == .english ? "About…" : (language == .traditionalChinese ? "關於…" : "关于…")
            let expectedSupport = language == .english ? "Support the Developer" : (language == .traditionalChinese ? "支持開發者" : "支持开发者")
            let expectedUpdates = language == .english ? "Check for Updates" : (language == .traditionalChinese ? "檢查更新" : "检查更新")
            let destinations = menu.menu.items.filter { !$0.isSeparatorItem }
            if L10n.key("检查更新") != expectedUpdates || destinations[2].title != expectedAbout || L10n.key("支持开发者") != expectedSupport {
                passed = false
                FileHandle.standardError.write(Data("[LOCALIZATION-TEST] FAIL updates/about/support language \(language.rawValue)\n".utf8))
            }
            let expectedVoice = language == .english ? "Buttons available; voice button disconnected" :
                (language == .traditionalChinese ? "一般按鍵可用，語音鍵未連線" : "普通按键可用，语音键未连接")
            if L10n.key(WorkspaceFooterState.voiceDisconnected.title) != expectedVoice {
                passed = false
                FileHandle.standardError.write(Data("[LOCALIZATION-TEST] FAIL BLE footer language \(language.rawValue)\n".utf8))
            }
            let expectedFailure: String
            switch language {
            case .english: expectedFailure = "Could not read the schemes. Original data was kept: Unsupported scheme file version"
            case .traditionalChinese: expectedFailure = "無法讀取方案，已保留原始資料：不支援的方案檔案版本"
            default: expectedFailure = "无法读取方案，原始数据已保留：不支持的方案文件版本"
            }
            if unreadable.loadError != expectedFailure || defaults.data(forKey: RemoteSchemeStore.storageKey) != source {
                passed = false
                FileHandle.standardError.write(Data("[LOCALIZATION-TEST] FAIL persistent load reason \(language.rawValue)\n".utf8))
            }
            let actual = L10n.key("设备与音频")
            if actual != expected { passed = false; FileHandle.standardError.write(Data("[LOCALIZATION-TEST] FAIL \(language.rawValue): \(actual)\n".utf8)) }
            let otherFailure = HIDOpenFailure.other(Int32(bitPattern: 0xE00002D7))
            let failureExpectations: [(HIDOpenFailure, String)]
            switch language {
            case .english:
                failureExpectations = [
                    (.notPrivileged, "HID capture failed: system blocks exclusive keyboard-class capture"),
                    (.notPermitted, "Input Monitoring is not active; re-add and allow Keyline.app in System Settings"),
                    (.exclusiveAccess, "Remote HID is in use; close any other Keyline or occupying app and retry"),
                    (.helperUnavailable, "HID helper needs repair"),
                    (.helperApprovalRequired, "Allow HID helper in Input Monitoring"),
                    (.helperNotInstalled, "HID helper needs to be installed"),
                    (.helperNeedsReinstall, "HID helper needs repair"),
                    (.helperNeedsUpdate, "HID helper needs an update"),
                    (otherFailure, "HID capture failed (0xE00002D7)")
                ]
            case .simplifiedChinese:
                failureExpectations = [
                    (.notPrivileged, "HID 接管失败：系统不允许独占键盘类遥控器"),
                    (.notPermitted, "输入监控未生效，请在系统设置重新添加并允许 Keyline.app"),
                    (.exclusiveAccess, "遥控器 HID 已被占用，请关闭其他 Keyline 或占用程序后重试"),
                    (.helperUnavailable, "按键助手需要修复"),
                    (.helperApprovalRequired, "请在输入监控中允许按键助手"),
                    (.helperNotInstalled, "需要安装按键助手"),
                    (.helperNeedsReinstall, "按键助手需要修复"),
                    (.helperNeedsUpdate, "按键助手需要更新"),
                    (otherFailure, "HID 接管失败 (0xE00002D7)")
                ]
            case .traditionalChinese:
                failureExpectations = [
                    (.notPrivileged, "HID 接管失敗：系統不允許獨佔鍵盤類遙控器"),
                    (.notPermitted, "輸入監控未生效，請在系統設定重新加入並允許 Keyline.app"),
                    (.exclusiveAccess, "遙控器 HID 已被佔用，請關閉其他 Keyline 或佔用程式後重試"),
                    (.helperUnavailable, "按鍵助手需要修復"),
                    (.helperApprovalRequired, "請在輸入監控中允許按鍵助手"),
                    (.helperNotInstalled, "需要安裝按鍵助手"),
                    (.helperNeedsReinstall, "按鍵助手需要修復"),
                    (.helperNeedsUpdate, "按鍵助手需要更新"),
                    (otherFailure, "HID 接管失敗 (0xE00002D7)")
                ]
            case .system:
                failureExpectations = []
            }
            for (failure, expectedMessage) in failureExpectations {
                let status = KeyboardCaptureStatus.hidOpenFailed(failure)
                let footer = WorkspaceFooterState.captureFailed(failure)
                if status.badgeLocalizedMessage(connected: false) != expectedMessage ||
                    footer.localizedTitle != expectedMessage {
                    passed = false
                    FileHandle.standardError.write(Data("[LOCALIZATION-TEST] FAIL capture failure \(failure.label) language \(language.rawValue)\n".utf8))
                }
            }
            let actionExpectations: [(String, String)]
            switch language {
            case .english:
                actionExpectations = [("安装", "Install"), ("更新", "Update"), ("修复", "Repair"),
                    ("卸载", "Uninstall"), ("系统设置…", "System Settings…")]
            case .simplifiedChinese:
                actionExpectations = [("安装", "安装"), ("更新", "更新"), ("修复", "修复"),
                    ("卸载", "卸载"), ("系统设置…", "系统设置…")]
            case .traditionalChinese:
                actionExpectations = [("安装", "安裝"), ("更新", "更新"), ("修复", "修復"),
                    ("卸载", "解除安裝"), ("系统设置…", "系統設置…")]
            case .system:
                actionExpectations = []
            }
            for (key, expected) in actionExpectations where L10n.key(key) != expected {
                passed = false
                FileHandle.standardError.write(Data("[LOCALIZATION-TEST] FAIL action title \(key) language \(language.rawValue)\n".utf8))
            }
            let pageCopyExpectations: [(String, String)]
            switch language {
            case .english:
                pageCopyExpectations = [
                    ("按键与连接", "Buttons & Connection"), ("接管遥控器按键", "Capture remote buttons"),
                    ("未安装", "Not Installed"), ("已安装", "Installed"),
                    ("需修复", "Repair Needed"), ("需更新", "Update Needed"), ("需授权", "Permission needed"),
                    ("音频可用", "Audio available"), ("音频不可用", "Audio unavailable"),
                    ("去允许", "Allow…"), ("重新打开", "Reopen"),
                    ("发送映射后的快捷键", "Send mapped shortcuts"),
                    ("读取输入与录入快捷键", "Read input and record shortcuts"),
                    ("连接遥控器的控制及音频通道", "Connect the remote’s control and audio channels"),
                    ("遥控器语音输入需要音频驱动", "Remote voice input needs the audio driver"),
                    ("需要安装按键助手", "HID helper needs to be installed"),
                    ("按键助手需要修复", "HID helper needs repair"),
                    ("请在输入监控中允许按键助手", "Allow HID helper in Input Monitoring"),
                    ("需要完成按键接管设置", "Complete button capture setup"),
                    ("蓝牙已关闭", "Bluetooth is off"), ("蓝牙不可用", "Bluetooth unavailable"),
                    ("未检测到遥控器", "No remote detected"),
                    ("遥控器语音尚未就绪", "Remote voice is not ready"),
                    ("请确认遥控器已开机，并在蓝牙设置中完成配对", "Make sure the remote is on and paired in Bluetooth Settings"),
                    ("安装失败", "Install failed"), ("卸载未完成", "Uninstall did not complete"),
                    ("修复失败", "Repair failed"), ("更新失败", "Update failed")]
            case .simplifiedChinese:
                pageCopyExpectations = [
                    ("按键与连接", "按键与连接"), ("接管遥控器按键", "接管遥控器按键"),
                    ("未安装", "未安装"), ("已安装", "已安装"),
                    ("需修复", "需修复"), ("需更新", "需更新"), ("需授权", "需授权"),
                    ("音频可用", "音频可用"), ("音频不可用", "音频不可用"),
                    ("去允许", "去允许"), ("重新打开", "重新打开"),
                    ("发送映射后的快捷键", "发送映射后的快捷键"),
                    ("读取输入与录入快捷键", "读取输入与录入快捷键"),
                    ("连接遥控器的控制及音频通道", "连接遥控器的控制及音频通道"),
                    ("遥控器语音输入需要音频驱动", "遥控器语音输入需要音频驱动"),
                    ("需要安装按键助手", "需要安装按键助手"),
                    ("按键助手需要修复", "按键助手需要修复"),
                    ("请在输入监控中允许按键助手", "请在输入监控中允许按键助手"),
                    ("需要完成按键接管设置", "需要完成按键接管设置"),
                    ("蓝牙已关闭", "蓝牙已关闭"), ("蓝牙不可用", "蓝牙不可用"),
                    ("未检测到遥控器", "未检测到遥控器"),
                    ("遥控器语音尚未就绪", "遥控器语音尚未就绪"),
                    ("请确认遥控器已开机，并在蓝牙设置中完成配对", "请确认遥控器已开机，并在蓝牙设置中完成配对"),
                    ("安装失败", "安装失败"), ("卸载未完成", "卸载未完成"),
                    ("修复失败", "修复失败"), ("更新失败", "更新失败")]
            case .traditionalChinese:
                pageCopyExpectations = [
                    ("按键与连接", "按鍵與連線"), ("接管遥控器按键", "接管遙控器按鍵"),
                    ("未安装", "未安裝"), ("已安装", "已安裝"),
                    ("需修复", "需修復"), ("需更新", "需更新"), ("需授权", "需授權"),
                    ("音频可用", "音訊可用"), ("音频不可用", "音訊無法使用"),
                    ("去允许", "去允許"), ("重新打开", "重新開啟"),
                    ("发送映射后的快捷键", "傳送映射後的快速鍵"),
                    ("读取输入与录入快捷键", "讀取輸入與錄入快捷鍵"),
                    ("连接遥控器的控制及音频通道", "連接遙控器的控制及音頻通道"),
                    ("遥控器语音输入需要音频驱动", "遙控器語音輸入需要音訊驅動程式"),
                    ("需要安装按键助手", "需要安裝按鍵助手"),
                    ("按键助手需要修复", "按鍵助手需要修復"),
                    ("请在输入监控中允许按键助手", "請在輸入監控中允許按鍵助手"),
                    ("需要完成按键接管设置", "需要完成按鍵接管設定"),
                    ("蓝牙已关闭", "藍牙已關閉"), ("蓝牙不可用", "藍牙無法使用"),
                    ("未检测到遥控器", "未偵測到遙控器"),
                    ("遥控器语音尚未就绪", "遙控器語音尚未就緒"),
                    ("请确认遥控器已开机，并在蓝牙设置中完成配对", "請確認遙控器已開啟，並在藍牙設定中完成配對"),
                    ("安装失败", "安裝失敗"), ("卸载未完成", "解除安裝未完成"),
                    ("修复失败", "修復失敗"), ("更新失败", "更新失敗")]
            case .system:
                pageCopyExpectations = []
            }
            for (key, expected) in pageCopyExpectations where L10n.key(key) != expected {
                passed = false
                FileHandle.standardError.write(Data("[LOCALIZATION-TEST] FAIL page copy \(key) language \(language.rawValue)\n".utf8))
            }
        }
        FileHandle.standardOutput.write(Data("[LOCALIZATION-TEST] bundle catalogs and persistent load message \(passed ? "PASS" : "FAIL"); isolated preferences only\n".utf8))
        return passed
    }
}
#endif
