import SwiftUI
#if DEBUG
import AppKit
#endif

enum PrivacyLightTone: Equatable {
    case green, yellow, red, gray

    var color: Color {
        switch self {
        case .green: Color(nsColor: .systemGreen)
        case .yellow: Color(nsColor: .systemYellow)
        case .red: Color(nsColor: .systemRed)
        case .gray: Color(nsColor: .systemGray)
        }
    }
}

/// Simplified two-state row indicators. The light is the only visible state;
/// its existing localized status word remains as accessibility/tooltip text.
struct PrivacyRowStatus: Equatable {
    let tone: PrivacyLightTone
    let accessibilityKey: String

    static func permission(granted: Bool) -> Self {
        Self(tone: granted ? .green : .yellow,
             accessibilityKey: granted ? "可用" : "需授权")
    }

    static func helper(_ state: HelperControlState) -> Self {
        let tone: PrivacyLightTone
        switch state {
        case .installed: tone = .green
        case .notInstalled, .needsUpdate: tone = .yellow
        case .needsRepair: tone = .red
        }
        return Self(tone: tone, accessibilityKey: state.statusKey)
    }

    /// Optional audio row stays simple: disabled gray, enabled normal green,
    /// enabled unavailable red when existing read-only state reports an
    /// explicit setup, permission, driver or output problem. No yellow state.
    static func audio(enabled: Bool,
                      setupError: Bool,
                      readiness: AudioDriverReadiness?,
                      permissionActionNeeded: Bool,
                      bluetoothGranted: Bool,
                      hasAudioIssue: Bool,
                      audioStatus: String) -> Self {
        guard enabled else {
            return Self(tone: .gray, accessibilityKey: "未启用")
        }
        let driverUnavailable: Bool
        if let readiness {
            switch readiness {
            case .compatible: driverUnavailable = false
            case .missing, .installedNotLoaded, .incompatible: driverUnavailable = true
            }
        } else {
            driverUnavailable = false
        }
        let driverInvalid = audioStatus == "音频驱动失效，请重新检查"
        let unavailable = setupError || driverUnavailable || permissionActionNeeded
            || !bluetoothGranted || hasAudioIssue || driverInvalid
        return unavailable
            ? Self(tone: .red, accessibilityKey: "音频不可用")
            : Self(tone: .green, accessibilityKey: "音频可用")
    }
}

/// Shared trailing control for every row on the Permissions & Privacy page.
/// Status light slot, spacing and fixed-width bordered action button are
/// identical across helper, permission and audio rows.
struct PrivacyStatusActionButton: View {
    static let statusLightSize: CGFloat = 8
    static let statusLightSlotWidth: CGFloat = 8
    static let statusToButtonSpacing: CGFloat = 10
    static let actionButtonWidth: CGFloat = 140
    static let actionButtonHeight: CGFloat = 28

    let status: PrivacyRowStatus
    let title: String
    var disabled = false
    var probeID: String? = nil
    let perform: () -> Void

    private var probePrefix: String { probeID ?? "privacy.action" }

    var body: some View {
        HStack(alignment: .center, spacing: Self.statusToButtonSpacing) {
            Circle()
                .fill(status.tone.color)
                .frame(width: Self.statusLightSize, height: Self.statusLightSize)
                .frame(width: Self.statusLightSlotWidth, height: Self.actionButtonHeight)
                .privacyLayoutProbe("\(probePrefix).statusLight")
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(L10n.key(status.accessibilityKey)))
                .help(L10n.key(status.accessibilityKey))
            actionButton
                .privacyLayoutProbe("\(probePrefix).button")
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var buttonLabel: some View {
        Text(L10n.key(title))
            .font(.system(size: 13))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(.primary)
            .opacity(disabled ? 0.5 : 1)
            .privacyLayoutProbe("\(probePrefix).label")
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }

    private func configured<Content: View>(_ button: Content) -> some View {
        button
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .frame(width: Self.actionButtonWidth, height: Self.actionButtonHeight)
            .disabled(disabled)
            .accessibilityLabel(Text(L10n.key(title)))
    }

    @ViewBuilder private var actionButton: some View {
        if let probeID {
            configured(Button(action: perform) {
                buttonLabel
            }.navigationProbe(probeID))
        } else {
            configured(Button(action: perform) {
                buttonLabel
            })
        }
    }
}

/// One shared leading column for every row on the Permissions & Privacy page:
/// a 24pt icon slot at 18pt secondary tint followed by the title/detail stack.
struct PrivacyRowLeading: View {
    let probeID: String
    let symbol: String
    let title: String
    let detail: String

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 18))
                .foregroundStyle(.secondary)
                .frame(width: 24)
                .privacyLayoutProbe("\(probeID).symbol")
            VStack(alignment: .leading, spacing: 5) {
                Text(L10n.key(title))
                    .privacyLayoutProbe("\(probeID).title")
                Text(L10n.key(detail)).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .privacyLayoutProbe("\(probeID).detail")
            }
            .privacyLayoutProbe("\(probeID).leadingText")
        }
    }
}

/// One shared row container so every privacy page row aligns its left content
/// and trailing status/action column identically.
struct PrivacySettingsRow: View {
    let probeID: String
    let status: PrivacyRowStatus
    let symbol: String
    let title: String
    let detail: String
    let actionTitle: String
    var disabled = false
    let perform: () -> Void
    var secondaryActionTitle: String? = nil
    var secondaryDisabled = false
    var secondaryPerform: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 16) {
            PrivacyRowLeading(probeID: probeID, symbol: symbol, title: title, detail: detail)
            Spacer(minLength: 8)
            if let secondaryActionTitle, let secondaryPerform {
                Button(L10n.key(secondaryActionTitle), action: secondaryPerform)
                    .navigationProbe("\(probeID).secondaryAction")
                    .buttonStyle(.bordered).controlSize(.small)
                    .disabled(secondaryDisabled)
                    .fixedSize()
                    .accessibilityLabel(Text(L10n.key(secondaryActionTitle)))
                    .privacyLayoutProbe("\(probeID).secondaryAction")
            }
            PrivacyStatusActionButton(status: status, title: actionTitle,
                                      disabled: disabled, probeID: probeID, perform: perform)
        }
        .font(.system(size: 13))
        .padding(16)
        .frame(minHeight: 58)
        .privacyLayoutProbe("\(probeID).row")
    }
}

/// Permission recovery replaces the primary action, never the row's layout.
struct PermissionSettingsRow: View {
    let title: String
    let detail: String
    let symbol: String
    let granted: Bool
    let action: PermissionSettingsAction
    var probeID: String? = nil
    let perform: () -> Void

    var body: some View {
        PrivacySettingsRow(probeID: probeID ?? "privacy.permission",
                           status: .permission(granted: granted),
                           symbol: symbol, title: title, detail: detail,
                           actionTitle: action.title,
                           perform: perform)
    }
}

extension View {
    @ViewBuilder func privacyLayoutProbe(_ id: String) -> some View {
        #if DEBUG
        modifier(PrivacyLayoutProbe(id: id))
        #else
        self
        #endif
    }
}

#if DEBUG
final class PrivacyLayoutRecorder {
    private var views: [String: NSView] = [:]

    fileprivate func register(_ view: NSView, for id: String) {
        views[id] = view
    }

    func frames(in root: NSView) -> [String: CGRect] {
        views.mapValues { view in view.convert(view.bounds, to: root) }
    }

    func attachedIDs(in root: NSView) -> Set<String> {
        Set(views.compactMap { id, view in view.isDescendant(of: root) ? id : nil })
    }
}

private struct PrivacyLayoutRecorderKey: EnvironmentKey {
    static let defaultValue: PrivacyLayoutRecorder? = nil
}

extension EnvironmentValues {
    var privacyLayoutRecorder: PrivacyLayoutRecorder? {
        get { self[PrivacyLayoutRecorderKey.self] }
        set { self[PrivacyLayoutRecorderKey.self] = newValue }
    }
}

private struct PrivacyLayoutProbeView: NSViewRepresentable {
    let id: String
    let recorder: PrivacyLayoutRecorder

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        recorder.register(view, for: id)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        recorder.register(nsView, for: id)
    }
}

private struct PrivacyLayoutProbe: ViewModifier {
    @Environment(\.privacyLayoutRecorder) private var recorder
    let id: String

    func body(content: Content) -> some View {
        if let recorder {
            content.background(PrivacyLayoutProbeView(id: id, recorder: recorder))
        } else {
            content
        }
    }
}

extension PermissionSettingsRow {
    @MainActor static func layoutSelfTest() -> Bool {
        var failures = 0
        func check(_ condition: Bool, _ label: String = "") {
            if !condition { failures += 1; FileHandle.standardError.write(Data("FAIL \(label)\n".utf8)) }
        }

        // Simplified light mapping.
        check(PrivacyRowStatus.permission(granted: true).tone == .green, "perm green")
        check(PrivacyRowStatus.permission(granted: false).tone == .yellow, "perm yellow")
        check(PrivacyRowStatus.permission(granted: true).accessibilityKey == "可用", "perm key true")
        check(PrivacyRowStatus.permission(granted: false).accessibilityKey == "需授权", "perm key false")
        let helperExpectations: [(HelperControlState, PrivacyLightTone, String)] = [
            (.installed, .green, "已安装"),
            (.notInstalled, .yellow, "未安装"),
            (.needsUpdate, .yellow, "需更新"),
            (.needsRepair, .red, "需修复")
        ]
        for (state, tone, key) in helperExpectations {
            let status = PrivacyRowStatus.helper(state)
            check(status.tone == tone && status.accessibilityKey == key, "helper \(state) \(status)")
        }
        func audio(enabled: Bool, setupError: Bool = false, readiness: AudioDriverReadiness? = nil,
                   permissionActionNeeded: Bool = false, bluetoothGranted: Bool = true,
                   hasAudioIssue: Bool = false, audioStatus: String = "等待使用") -> PrivacyRowStatus {
            .audio(enabled: enabled, setupError: setupError, readiness: readiness,
                   permissionActionNeeded: permissionActionNeeded, bluetoothGranted: bluetoothGranted,
                   hasAudioIssue: hasAudioIssue, audioStatus: audioStatus)
        }
        check(audio(enabled: false).tone == .gray && audio(enabled: false).accessibilityKey == "未启用", "audio disabled")
        check(audio(enabled: false, setupError: true, readiness: .missing, permissionActionNeeded: true,
                    bluetoothGranted: false, hasAudioIssue: true).tone == .gray, "audio disabled overrides")
        check(audio(enabled: true).tone == .green && audio(enabled: true).accessibilityKey == "音频可用", "audio ready")
        check(audio(enabled: true, readiness: .compatible(1)).tone == .green, "audio compatible")
        for unavailable in [
            audio(enabled: true, setupError: true),
            audio(enabled: true, readiness: .missing),
            audio(enabled: true, readiness: .installedNotLoaded),
            audio(enabled: true, readiness: .incompatible),
            audio(enabled: true, permissionActionNeeded: true),
            audio(enabled: true, bluetoothGranted: false),
            audio(enabled: true, hasAudioIssue: true),
            audio(enabled: true, audioStatus: "音频驱动失效，请重新检查")
        ] {
            check(unavailable.tone == .red && unavailable.accessibilityKey == "音频不可用", "audio unavailable \(unavailable)")
        }

        let prior = AppLanguage.previewLanguage
        defer { AppLanguage.previewLanguage = prior }
        let button = PrivacyStatusActionButton.actionButtonWidth
        let buttonHeight = PrivacyStatusActionButton.actionButtonHeight
        let lightWidth = PrivacyStatusActionButton.statusLightSlotWidth
        let spacing = PrivacyStatusActionButton.statusToButtonSpacing
        var renderedCaseCount = 0
        for language in [AppLanguage.simplifiedChinese, .english, .traditionalChinese] {
            AppLanguage.previewLanguage = language
            for width in [CGFloat(580), 700] {
                let fixture = PrivacyLayoutFixture()
                let recorder = PrivacyLayoutRecorder()
                let host = NSHostingView(rootView: fixture
                    .environment(\.privacyLayoutRecorder, recorder))
                host.frame = NSRect(x: 0, y: 0, width: width, height: 3000)
                host.layoutSubtreeIfNeeded()
                let frames = recorder.frames(in: host)
                var rowHeights: [CGFloat] = []
                var buttonRightEdge: CGFloat?
                var lightColumnX: CGFloat?
                var symbolColumnX: CGFloat?
                var titleColumnX: CGFloat?
                var detailColumnX: CGFloat?
                for entry in fixture.entries {
                    let prefix = entry.id
                    guard let row = frames["\(prefix).row"],
                          let light = frames["\(prefix).statusLight"],
                          let action = frames["\(prefix).button"],
                          let label = frames["\(prefix).label"],
                          let symbol = frames["\(prefix).symbol"],
                          let title = frames["\(prefix).title"],
                          let detail = frames["\(prefix).detail"],
                          let leadingText = frames["\(prefix).leadingText"] else {
                        failures += 1
                        continue
                    }
                    renderedCaseCount += 1
                    check(abs(action.width - button) < 0.5, "\(entry.id) action width \(action)")
                    check(abs(action.height - buttonHeight) < 0.5, "\(entry.id) action height \(action)")
                    check(abs(light.width - lightWidth) < 0.5, "\(entry.id) light width \(light)")
                    check(abs(light.height - buttonHeight) < 0.5, "\(entry.id) light height \(light)")
                    check(abs(action.minX - light.maxX - spacing) < 0.5, "\(entry.id) spacing")
                    check(abs(symbol.width - 24) < 0.5, "\(entry.id) symbol width \(symbol)")
                    check(symbol.height > 0 && title.height > 0 && detail.height > 0, "\(entry.id) leading probes")
                    check(abs(symbol.midY - leadingText.midY) < 0.75, "\(entry.id) symbol centered \(symbol) \(leadingText)")
                    check(abs(title.minX - detail.minX) < 0.5, "\(entry.id) title/detail left edge \(title) \(detail)")
                    check(abs(title.minX - (symbol.maxX + 14)) < 0.75, "\(entry.id) symbol spacing \(symbol) \(title)")
                    check(title.maxX <= leadingText.maxX + 0.5 && detail.maxX <= leadingText.maxX + 0.5,
                          "\(entry.id) leading text inside column \(title) \(detail) \(leadingText)")
                    if let buttonRightEdge {
                        check(abs(action.maxX - buttonRightEdge) < 0.5, "\(entry.id) right edge \(action.maxX) vs \(buttonRightEdge)")
                    } else {
                        buttonRightEdge = action.maxX
                    }
                    if let lightColumnX {
                        check(abs(light.minX - lightColumnX) < 0.5, "\(entry.id) light col \(light.minX) vs \(lightColumnX)")
                    } else {
                        lightColumnX = light.minX
                    }
                    if let symbolColumnX {
                        check(abs(symbol.minX - symbolColumnX) < 0.5, "\(entry.id) symbol col \(symbol.minX) vs \(symbolColumnX)")
                    } else {
                        symbolColumnX = symbol.minX
                    }
                    if let titleColumnX {
                        check(abs(title.minX - titleColumnX) < 0.5, "\(entry.id) title col \(title.minX) vs \(titleColumnX)")
                    } else {
                        titleColumnX = title.minX
                    }
                    if let detailColumnX {
                        check(abs(detail.minX - detailColumnX) < 0.5, "\(entry.id) detail col \(detail.minX) vs \(detailColumnX)")
                    } else {
                        detailColumnX = detail.minX
                    }
                    check(entry.status.accessibilityKey.isEmpty == false, "\(entry.id) key")
                    // Text stays single-line, centered and inside the pressed control.
                    let labelHeight = NSHostingView(rootView: Text(L10n.key(entry.title))
                        .font(.system(size: 13)).lineLimit(1).fixedSize(horizontal: true, vertical: false))
                        .fittingSize.height
                    let labelWidth = NSHostingView(rootView: Text(L10n.key(entry.title))
                        .font(.system(size: 13)).lineLimit(1).fixedSize(horizontal: true, vertical: false))
                        .fittingSize.width
                    check(abs(label.height - labelHeight) < 0.75, "\(entry.id) label h \(label) vs \(labelHeight)")
                    check(abs(label.width - labelWidth) < 0.75, "\(entry.id) label w \(label) vs \(labelWidth)")
                    check(abs(label.midX - action.midX) < 0.75, "\(entry.id) label centerx \(label) \(action)")
                    check(abs(label.midY - action.midY) < 0.75, "\(entry.id) label centery \(label) \(action)")
                    check(label.minX >= action.minX + 4 && label.maxX <= action.maxX - 4, "\(entry.id) label inside \(label) \(action)")
                    check(row.height > 0 && row.height.isFinite, "\(entry.id) row height \(row)")
                    rowHeights.append(row.height)
                }
                if let first = rowHeights.first {
                    check(rowHeights.allSatisfy { abs($0 - first) < 0.75 }, "row heights \(rowHeights.min() ?? 0)-\(rowHeights.max() ?? 0)")
                }
                if failures > 0 {
                    break
                }
            }
            if failures > 0 { break }
        }
        // The fixture covers helper states, admin-disabled helper state,
        // every permission row/action/grant state and all audio states.
        if failures == 0 {
            let expectedCases = PrivacyLayoutFixture().entries.count * 3 * 2
            check(renderedCaseCount == expectedCases, "count \(renderedCaseCount) vs \(expectedCases)")
        }
        if let directory = ProcessInfo.processInfo.environment["KEYLINE_PRIVACY_LAYOUT_CAPTURE_DIR"] {
            if !capturePreviews(directory: directory) { failures += 1 }
        }
        FileHandle.standardOutput.write(Data("[PERMISSION-ACTION-SLOT] \(renderedCaseCount) layouts failures=\(failures)\n".utf8))
        return failures == 0
    }

    @MainActor private static func capturePreviews(directory: String) -> Bool {
        let prior = AppLanguage.previewLanguage
        defer { AppLanguage.previewLanguage = prior }
        var ok = true
        for language in [AppLanguage.simplifiedChinese, .english, .traditionalChinese] {
            AppLanguage.previewLanguage = language
            for appearanceName in ["aqua", "darkAqua"] {
                let preview = PrivacyLayoutFixture(representativeOnly: true)
                    .frame(width: 660)
                    .padding(20)
                    .background(Color(nsColor: .windowBackgroundColor))
                let host = NSHostingView(rootView: preview)
                host.appearance = NSAppearance(named: appearanceName == "aqua" ? .aqua : .darkAqua)
                host.frame = NSRect(x: 0, y: 0, width: 700, height: 420)
                host.layoutSubtreeIfNeeded()
                guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
                    ok = false; continue
                }
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let suffix = appearanceName == "aqua" ? "light" : "dark"
                let file = URL(fileURLWithPath: directory)
                    .appendingPathComponent("\(language.rawValue)-privacy-\(suffix).png")
                guard let data = bitmap.representation(using: .png, properties: [:]),
                      (try? data.write(to: file)) != nil else {
                    ok = false; continue
                }
            }
        }
        return ok
    }
}

private struct PrivacyLayoutFixture: View {
    struct Entry {
        let id: String
        let status: PrivacyRowStatus
        let title: String
        let leadingTitle: String
        let symbol: String
        let detail: String
        let disabled: Bool
        let kind: Kind

        enum Kind {
            case helper
            case permission(PermissionSettingsAction, Bool)
            case audio
        }
    }

    let representativeOnly: Bool
    let entries: [Entry]

    init(representativeOnly: Bool = false) {
        self.representativeOnly = representativeOnly
        if representativeOnly {
            entries = [
                .init(id: "preview.helper", status: .helper(.needsRepair), title: HelperControlState.needsRepair.actionTitleKey,
                      leadingTitle: "按键助手", symbol: "wrench.and.screwdriver", detail: "接管遥控器按键",
                      disabled: false, kind: .helper),
                .init(id: "preview.accessibility", status: .permission(granted: true), title: PermissionSettingsAction.settings.title,
                      leadingTitle: "辅助功能", symbol: "command", detail: "发送映射后的快捷键", disabled: false,
                      kind: .permission(.settings, true)),
                .init(id: "preview.inputMonitoring", status: .permission(granted: false), title: PermissionSettingsAction.request.title,
                      leadingTitle: "输入监控", symbol: "keyboard", detail: "读取输入与录入快捷键", disabled: false,
                      kind: .permission(.request, false)),
                .init(id: "preview.bluetooth", status: .permission(granted: true), title: PermissionSettingsAction.settings.title,
                      leadingTitle: "蓝牙", symbol: "antenna.radiowaves.left.and.right",
                      detail: "连接遥控器的控制及音频通道", disabled: false,
                      kind: .permission(.settings, true)),
                .init(id: "preview.audio", status: .audio(enabled: false, setupError: false, readiness: nil,
                                                         permissionActionNeeded: false, bluetoothGranted: true,
                                                         hasAudioIssue: false, audioStatus: "未接入"),
                      title: "设备与音频", leadingTitle: "遥控器音频", symbol: "mic",
                      detail: "遥控器语音输入需要音频驱动", disabled: false, kind: .audio)
            ]
            return
        }
        var rows: [Entry] = []
        for state in [HelperControlState.notInstalled, .installed, .needsUpdate, .needsRepair] {
            for disabled in [false, true] {
                rows.append(.init(id: "helper.\(state.statusKey).\(disabled)",
                                  status: .helper(state), title: state.actionTitleKey,
                                  leadingTitle: PrivacySettingsLayout.row(.helper).title,
                                  symbol: PrivacySettingsLayout.row(.helper).symbol,
                                  detail: PrivacySettingsLayout.row(.helper).detail,
                                  disabled: disabled, kind: .helper))
            }
        }
        for spec in PrivacySettingsLayout.rows where spec.id != .helper {
            for action in PermissionSettingsAction.allCases {
                for granted in [false, true] {
                    rows.append(.init(id: "permission.\(spec.id.rawValue).\(action.title).\(granted)",
                                      status: .permission(granted: granted), title: action.title,
                                      leadingTitle: spec.title, symbol: spec.symbol, detail: spec.detail,
                                      disabled: false, kind: .permission(action, granted)))
                }
            }
        }
        let audioCases: [(String, PrivacyRowStatus)] = [
            ("disabled", .audio(enabled: false, setupError: false, readiness: nil,
                                permissionActionNeeded: false, bluetoothGranted: true,
                                hasAudioIssue: false, audioStatus: "未接入")),
            ("ready", .audio(enabled: true, setupError: false, readiness: nil,
                             permissionActionNeeded: false, bluetoothGranted: true,
                             hasAudioIssue: false, audioStatus: "等待使用")),
            ("unavailable", .audio(enabled: true, setupError: false, readiness: nil,
                                   permissionActionNeeded: false, bluetoothGranted: true,
                                   hasAudioIssue: true, audioStatus: "音频通道启动失败，未开始转发；按键控制不受影响。"))
        ]
        for (name, status) in audioCases {
            rows.append(.init(id: "audio.\(name)", status: status, title: "设备与音频",
                              leadingTitle: PrivacySettingsLayout.audioTitle,
                              symbol: PrivacySettingsLayout.audioSymbol,
                              detail: PrivacySettingsLayout.audioDetail,
                              disabled: false, kind: .audio))
        }
        entries = rows
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(entries.enumerated()), id: \.offset) { index, entry in
                if index > 0 { Divider() }
                switch entry.kind {
                case .helper:
                    PrivacySettingsRow(probeID: entry.id, status: entry.status,
                                       symbol: entry.symbol, title: entry.leadingTitle, detail: entry.detail,
                                       actionTitle: entry.title, disabled: entry.disabled, perform: {})
                case let .permission(action, granted):
                    PermissionSettingsRow(title: entry.leadingTitle, detail: entry.detail, symbol: entry.symbol,
                                          granted: granted, action: action, probeID: entry.id, perform: {})
                case .audio:
                    PrivacySettingsRow(probeID: entry.id, status: entry.status,
                                       symbol: entry.symbol, title: entry.leadingTitle, detail: entry.detail,
                                       actionTitle: entry.title, disabled: entry.disabled, perform: {})
                }
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
    }
}
#endif
