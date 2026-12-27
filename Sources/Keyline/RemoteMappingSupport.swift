import Foundation

enum SupportedRemoteID: String, CaseIterable, Identifiable, Codable {
    case chromecast

    var id: String { rawValue }

    var title: String {
        switch self {
        case .chromecast: "Chromecast Voice Remote"
        }
    }

    var signature: String {
        switch self {
        case .chromecast: "18D1 · 9450"
        }
    }
}

/// Presentation metadata for the physical control, independent of any active scheme.
struct RemoteButtonDefinition: Identifiable, Hashable {
    let id: String
    let title: String
    let symbol: String

    var voiceControlled: Bool { id == "voice" }
    var remappable: Bool { true }
}

enum RemoteProfiles {
    static let chromecastButtons: [RemoteButtonDefinition] = [
        .init(id: "03", title: L10n.text("方向上", "Up"), symbol: "arrow.up"),
        .init(id: "04", title: L10n.text("方向下", "Down"), symbol: "arrow.down"),
        .init(id: "05", title: L10n.text("方向左", "Left"), symbol: "arrow.left"),
        .init(id: "06", title: L10n.text("方向右", "Right"), symbol: "arrow.right"),
        .init(id: "07", title: L10n.text("确认", "Select"), symbol: "circle.inset.filled"),
        .init(id: "0B", title: L10n.text("返回", "Back"), symbol: "chevron.backward"),
        .init(id: "0A", title: "Home", symbol: "house"),
        .init(id: "0E", title: "YouTube", symbol: "play.rectangle"),
        .init(id: "voice", title: L10n.text("语音", "Voice"), symbol: "mic"),
        .init(id: "08", title: L10n.text("静音", "Mute"), symbol: "speaker.slash"),
        .init(id: "0F", title: "Netflix", symbol: "n.square"),
        .init(id: "01", title: L10n.text("电源", "Power"), symbol: "power"),
        .init(id: "11", title: L10n.text("信源", "Input"), symbol: "rectangle.on.rectangle"),
        .init(id: "0C", title: L10n.text("音量＋", "Volume Up"), symbol: "speaker.plus"),
        .init(id: "0D", title: L10n.text("音量－", "Volume Down"), symbol: "speaker.minus"),
    ]

    private static let chromecastButtonIndex = Dictionary(uniqueKeysWithValues: chromecastButtons.map { ($0.id, $0) })

    static func buttons(for remote: SupportedRemoteID) -> [RemoteButtonDefinition] {
        switch remote {
        case .chromecast: chromecastButtons
        }
    }

    static func button(id: String, for remote: SupportedRemoteID) -> RemoteButtonDefinition? {
        switch remote {
        case .chromecast: chromecastButtonIndex[id]
        }
    }
}

struct RemoteCustomShortcut: Codable, Hashable {
    let keyCode: UInt16
    let flags: UInt64
    let label: String

}

