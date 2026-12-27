import Foundation
import CoreGraphics

/// Persistent product model. It deliberately has no HID, TCC, audio, or event-posting side effects.
struct RemoteScheme: Codable, Equatable, Identifiable {
    enum Scope: Codable, Equatable {
        case global
        case application(bundleIdentifier: String, name: String)
        var bundleIdentifier: String? {
            if case let .application(id, _) = self { return id }; return nil
        }
        var title: String {
            if case let .application(_, name) = self { return name }; return L10n.key("所有应用")
        }
    }
    var id: UUID
    var name: String
    var scope: Scope
    var enabled: Bool
    var preset: Preset?
    var bindings: [String: [String: SchemeBinding]]
    // The retired WeRead identifier remains readable for already saved user schemes.
    enum Preset: String, Codable { case global, codex, browser, weread, tingxiaozao }
    static let maximumNameLength = 80
    static let defaultName = "默认方案"
    static let copySuffixKey = "副本"

    // Stored names can carry the marker from a different display language.
    static func copySuffix(in title: String) -> Range<String.Index>? {
        let pattern = #"(?: ?\#(copySuffixKey)| Copy)(?: [0-9]{1,3})?\z"#
        guard let suffix = title.range(of: pattern, options: .regularExpression),
              suffix.lowerBound != title.startIndex else { return nil }
        return suffix
    }
    var displayName: String { displayName(for: name) }
    func displayName(for name: String) -> String {
        isGlobal && name == Self.defaultName ? L10n.key(name) : name
    }
    var isGlobal: Bool { scope == .global }
    func binding(_ button: String, remote: SupportedRemoteID) -> SchemeBinding {
        bindings[remote.rawValue]?[button] ?? (isGlobal ? .disabled : .inherit)
    }
}

enum SchemeBinding: Codable, Equatable {
    case inherit, disabled
    case shortcut(RemoteCustomShortcut)
    case media(SystemMediaShortcut)
    var title: String {
        switch self {
        case .inherit: "继承默认方案"
        case .disabled: "禁用"
        case let .shortcut(key): key.label
        case let .media(key): key.title
        }
    }
}

enum SchemeResolution: Equatable {
    case disabled
    case shortcut(RemoteCustomShortcut)
    case media(SystemMediaShortcut)
}

struct RemoteSchemeArchive: Codable, Equatable {
    static let currentVersion = 5
    let version: Int
    var schemes: [RemoteScheme]
    var builtInDefaultID: UUID?
    // The selected row carries the route’s enabled state, including when paused.
    var selectedDefaultID: UUID?

    init(schemes: [RemoteScheme], builtInDefaultID: UUID? = nil, selectedDefaultID: UUID? = nil) {
        version = Self.currentVersion
        self.schemes = schemes
        self.builtInDefaultID = builtInDefaultID
        self.selectedDefaultID = selectedDefaultID
    }
    static func starter(enabled preset: RemoteScheme.Preset,
                        bindings: (RemoteScheme.Preset) -> [String: [String: SchemeBinding]]) -> Self {
        let id = UUID()
        return Self(schemes: [
            RemoteScheme(id: id, name: RemoteScheme.defaultName, scope: .global,
                         enabled: preset == .global, preset: .global, bindings: bindings(.global)),
            RemoteScheme(id: UUID(), name: "Codex", scope: .application(bundleIdentifier: "com.openai.codex", name: "Codex"),
                         enabled: preset == .codex, preset: .codex, bindings: bindings(.codex)),
            RemoteScheme(id: UUID(), name: "浏览器", scope: .application(bundleIdentifier: "com.apple.Safari", name: "Safari"),
                         enabled: preset == .browser, preset: .browser, bindings: bindings(.browser)),
            RemoteScheme(id: UUID(), name: "听小灶", scope: .application(bundleIdentifier: "app.littlestove.player.direct", name: "听小灶"),
                         enabled: preset == .tingxiaozao, preset: .tingxiaozao, bindings: bindings(.tingxiaozao)),
        ], builtInDefaultID: id, selectedDefaultID: id)
    }
    private enum CodingKeys: String, CodingKey { case version, schemes, builtInDefaultID, selectedDefaultID }
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        guard version == Self.currentVersion else { throw SchemeStoreError.invalid("不支持的方案文件版本") }
        schemes = try container.decode([RemoteScheme].self, forKey: .schemes)
        builtInDefaultID = try container.decodeIfPresent(UUID.self, forKey: .builtInDefaultID)
        selectedDefaultID = try container.decodeIfPresent(UUID.self, forKey: .selectedDefaultID)
    }
}

enum SchemeStoreError: LocalizedError {
    case invalid(String), conflict(String), persistence(String)
    var errorDescription: String? {
        switch self {
        case let .invalid(message), let .conflict(message), let .persistence(message): message
        }
    }
}

