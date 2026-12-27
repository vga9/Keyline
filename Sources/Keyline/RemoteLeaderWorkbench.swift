import CoreGraphics
import SwiftUI

/// Geometry belongs to the device, never to a scheme.
struct RemoteLeaderWorkbench: View {
    let remote: SupportedRemoteID
    let scheme: RemoteScheme
    var global: RemoteScheme? = nil
    @Binding var selectedButton: String?
    var pressedButtons: Set<String> = []
    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let height = min(560, size.height - 30)
            let imageWidth = height * RemoteArtwork.size.width / RemoteArtwork.size.height
            let artwork = RemoteArtwork.layout(for: remote)
            let origin = CGPoint(x: (size.width - imageWidth) / 2, y: (size.height - height) / 2)
            let labelWidth = min(210, (size.width - imageWidth) / 2 - 48)
            let step = min(62, (size.height - 54) / 9)
            let top: CGFloat = 28
            ZStack(alignment: .topLeading) {
                RemoteArtworkView(remote: remote, pressedButtons: pressedButtons, selectedButton: selectedButton) { selectedButton = $0 }
                    .frame(width: imageWidth, height: height)
                    .position(x: size.width / 2, y: size.height / 2)
                    .shadow(color: .black.opacity(0.08), radius: 14, x: 0, y: 9)
                    .zIndex(1)
                ForEach(artwork.keys) { anchor in
                    if let button = RemoteProfiles.button(id: anchor.id, for: remote) {
                        let buttonTitle = L10n.key(button.workspaceTitle)
                        let bindingTitle = scheme.workspaceBindingTitle(for: button, remote: remote, global: global)
                        let point = CGPoint(x: origin.x + anchor.center.x / RemoteArtwork.size.width * imageWidth, y: origin.y + anchor.center.y / RemoteArtwork.size.height * height)
                        let rowY = top + CGFloat(anchor.row) * step
                        let edgeX = anchor.left ? 28 + labelWidth : size.width - 28 - labelWidth
                        let pressed = pressedButtons.contains(remote.rawValue + "." + anchor.id)
                        let active = selectedButton == anchor.id
                        let tint: Color = pressed ? .green : active ? .accentColor : Color(nsColor: .separatorColor)
                        Path { path in
                            path.move(to: point)
                            path.addLine(to: CGPoint(x: anchor.left ? origin.x - 24 : origin.x + imageWidth + 24, y: rowY))
                            path.addLine(to: CGPoint(x: edgeX, y: rowY))
                        }.stroke(tint.opacity(active ? 0.8 : 0.6), lineWidth: active ? 1.5 : 0.8)
                        Button { selectedButton = anchor.id } label: {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(buttonTitle).font(.system(size: 11)).foregroundStyle(.secondary)
                                    Text(bindingTitle).font(.system(size: 13, weight: .medium)).foregroundStyle(.primary)
                                        .lineLimit(1).truncationMode(.tail)
                                }
                                Spacer(minLength: 0)
                            }.padding(.horizontal, 11).padding(.vertical, 9)
                                .frame(width: labelWidth, height: 49, alignment: .leading)
                                .background(pressed ? Color.green.opacity(0.15) : active ? Color.accentColor.opacity(0.07) : Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 9))
                                .overlay(RoundedRectangle(cornerRadius: 9).stroke(active ? Color.accentColor.opacity(0.6) : Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 0.6))
                        }.buttonStyle(.plain)
                            .accessibilityLabel(Text(verbatim: "\(buttonTitle), \(bindingTitle)"))
                            .position(x: anchor.left ? 28 + labelWidth / 2 : size.width - 28 - labelWidth / 2, y: rowY)
                            .zIndex(2)
                    }
                }
            }
        }.padding(.vertical, 12)
    }
}

extension RemoteScheme {
    func workspaceBindingTitle(for button: RemoteButtonDefinition, remote: SupportedRemoteID, global: RemoteScheme?) -> String {
        guard button.remappable else { return L10n.key("遥控器功能") }
        return binding(button.id, remote: remote).workspaceTitle(button: button.id, remote: remote, global: global)
    }
}

extension SchemeBinding {
    func workspaceTitle(button: String, remote: SupportedRemoteID, global: RemoteScheme?) -> String {
        guard self == .inherit else { return workspaceTitle }
        guard let global, global.enabled else { return L10n.key("默认已暂停") }
        return global.binding(button, remote: remote).workspaceTitle
    }

    var workspaceTitle: String {
        switch self {
        case .disabled, .inherit: return L10n.key("已禁用")
        case let .shortcut(key): return L10n.key(key.label)
        case let .media(key):
            return ShortcutRecordingSupport.modifierPrefix(CGEventFlags(rawValue: key.flags)) + L10n.key(key.key.title)
        }
    }
}

extension RemoteButtonDefinition {
    private static let workspaceTitles: [String: String] = [
        "03": "方向上", "04": "方向下", "05": "方向左", "06": "方向右", "07": "确认",
        "0B": "返回", "0A": "主页", "0E": "YouTube", "voice": "麦克风键", "08": "静音",
        "0F": "Netflix", "01": "电源", "11": "信源", "0C": "音量 +", "0D": "音量 −",
        "mouseMode": "鼠标模式", "k2A": "删除", "cE2": "静音", "c224": "返回", "k65": "菜单",
        "c196": "搜索", "k52": "方向上", "k51": "方向下", "k50": "方向左", "k4F": "方向右",
        "k28": "确认", "k4B": "翻页 +", "k4E": "翻页 −", "cE9": "音量 +", "cEA": "音量 −", "s01": "电源"
    ]
    /// The new workspace currently ships a Chinese copy deck; do not mix the
    /// legacy console's process-locale labels into that deck.
    var workspaceTitle: String {
        Self.workspaceTitles[id] ?? title
    }
}
