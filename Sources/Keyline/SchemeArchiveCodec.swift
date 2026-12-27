import Carbon.HIToolbox
import Foundation
import CoreGraphics

/// The only boundary allowed to understand retired scheme representations.
/// Runtime/UI/undo always receive current bindings: inherit, disabled, keyboard or media.
struct SchemeArchiveRead {
    var archive: RemoteSchemeArchive
    let requiresRewrite: Bool
    let notices: [String]
}

enum SchemeArchiveCodec {
    static let maximumTransferSize = 512 * 1024
    // Compact local archives need room for v5 metadata and legacy actions expanded into shortcuts.
    static let maximumLibrarySize = 4 * 1024 * 1024
    static var backupDirectory: URL {
        AppStorage.applicationSupportDirectory.appendingPathComponent("Backups", isDirectory: true)
    }
    private struct Header: Decodable { let version: Int }

    @MainActor
    static func encodeLibrary(_ archive: RemoteSchemeArchive) throws -> Data {
        try RemoteSchemeStore.validate(archive, requireGlobal: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(archive)
        guard data.count <= maximumLibrarySize else { throw SchemeStoreError.invalid("方案库空间不足") }
        return data
    }

    // Single-scheme transfer retains the v4 wire format used by earlier releases.
    static func encodeTransfer(_ scheme: RemoteScheme) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let archive = V4Archive(version: 4, schemes: [scheme])
        let readable = try encoder.encode(archive)
        if readable.count <= maximumTransferSize { return readable }
        // Preserve v4 exchange compatibility when indentation alone takes the file over the limit.
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let compact = try encoder.encode(archive)
        guard compact.count <= maximumTransferSize else { throw SchemeStoreError.invalid("方案文件不能超过 512 KB") }
        return compact
    }

    static func decodeTransfer(_ data: Data) throws -> SchemeArchiveRead {
        guard data.count <= maximumTransferSize else { throw SchemeStoreError.invalid("方案文件不能超过 512 KB") }
        return try decodeLibrary(data)
    }

    static func decodeLibrary(_ data: Data) throws -> SchemeArchiveRead {
        guard data.count <= maximumLibrarySize else { throw SchemeStoreError.invalid("方案文件过大") }
        let decoder = JSONDecoder()
        let version = try decoder.decode(Header.self, from: data).version
        guard (1...RemoteSchemeArchive.currentVersion).contains(version) else {
            throw SchemeStoreError.invalid("不支持的方案文件版本")
        }
        if version < RemoteSchemeArchive.currentVersion, data.count > maximumTransferSize {
            throw SchemeStoreError.invalid("方案文件不能超过 512 KB")
        }
        if version >= 4 {
            // Do not silently accept retired fields under a current version tag.
            let shape = try decoder.decode(CurrentShape.self, from: data)
            guard shape.schemes.allSatisfy({ !$0.hasRetiredFields }) else {
                throw SchemeStoreError.invalid("当前方案格式不包含收音配置")
            }
            if version == RemoteSchemeArchive.currentVersion {
                return SchemeArchiveRead(archive: try decoder.decode(RemoteSchemeArchive.self, from: data),
                                         requiresRewrite: false, notices: [])
            }
            return migrate(try decoder.decode(V4Archive.self, from: data).schemes)
        }
        let old = try decoder.decode(LegacyArchive.self, from: data)
        var notices: [String] = []
        let schemes = try old.schemes.map { scheme in
            if scheme.microphone != nil {
                guard version >= 3 else {
                    throw SchemeStoreError.invalid("遥控器收音配置无效")
                }
            }
            var bindings: [String: [String: SchemeBinding]] = [:]
            for (remoteID, keys) in scheme.bindings {
                guard let remote = SupportedRemoteID(rawValue: remoteID) else {
                    // Retired/unknown device maps are opaque to runtime validation.
                    bindings[remoteID] = keys.mapValues { value in
                        switch value {
                        case .inherit: return .inherit
                        case .disabled: return .disabled
                        case let .shortcut(key), let .voice(key, _): return .shortcut(key)
                        case let .media(key): return .media(key)
                        case let .system(action): return action.binding ?? .disabled
                        }
                    }
                    continue
                }
                for (id, value) in keys {
                    guard let button = RemoteProfiles.buttons(for: remote).first(where: { $0.id == id }) else {
                        throw SchemeStoreError.invalid("未知遥控器按键")
                    }
                    if !button.remappable {
                        guard case .disabled = value else { throw SchemeStoreError.invalid("硬件按键不可绑定") }
                    }
                    let normalized: SchemeBinding
                    switch value {
                    case .inherit: normalized = .inherit
                    case .disabled: normalized = .disabled
                    case let .shortcut(key):
                        guard version >= 3 || !button.voiceControlled else {
                            throw SchemeStoreError.invalid("方案版本不支持此绑定")
                        }
                        normalized = .shortcut(key)
                    case let .media(key):
                        guard version >= 2, version >= 3 || !button.voiceControlled else {
                            throw SchemeStoreError.invalid("方案版本不支持此媒体绑定")
                        }
                        normalized = .media(key)
                    case let .voice(key, _):
                        guard button.voiceControlled else { throw SchemeStoreError.invalid("语音快捷键无效") }
                        normalized = .shortcut(key)
                    case let .system(action):
                        guard !button.voiceControlled else { throw SchemeStoreError.invalid("不支持的系统按键") }
                        if let binding = action.binding { normalized = binding }
                        else {
                            normalized = .disabled
                            notices.append(scheme.name + " · " + button.title + "：" + L10n.key("旧睡眠脚本已停用，请重新绑定。"))
                        }
                    }
                    bindings[remoteID, default: [:]][id] = normalized
                }
            }
            return RemoteScheme(id: scheme.id, name: scheme.name, scope: scheme.scope,
                                enabled: scheme.enabled, preset: scheme.preset, bindings: bindings)
        }
        return migrate(schemes, notices: notices)
    }

    private static func migrate(_ schemes: [RemoteScheme], notices: [String] = []) -> SchemeArchiveRead {
        var archive = RemoteSchemeArchive(schemes: schemes)
        let defaults = schemes.indices.filter { schemes[$0].isGlobal }
        if defaults.count == 1, let index = defaults.first {
            let original = schemes[index]
            archive.builtInDefaultID = original.id
            archive.selectedDefaultID = original.id
            if original.name == "全局" {
                archive.schemes[index].name = RemoteScheme.defaultName
            }
        }
        return SchemeArchiveRead(archive: archive, requiresRewrite: true, notices: notices)
    }

    /// Backup must succeed before replacing an existing local library.
    /// Test suites stay isolated; only production writes the application backup folder.
    static func preserveOriginal(_ data: Data, defaults: UserDefaults) throws {
        let version = try JSONDecoder().decode(Header.self, from: data).version
        let backupVersion = version < 4 ? 4 : RemoteSchemeArchive.currentVersion
        guard defaults === UserDefaults.standard else {
            if defaults.data(forKey: "remoteSchemes.beforeV\(backupVersion)") == nil {
                defaults.set(data, forKey: "remoteSchemes.beforeV\(backupVersion)")
            }
            return
        }
        let folder = backupDirectory
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: folder.appendingPathComponent("schemes-before-keyline-v\(backupVersion)-\(UUID().uuidString).json"),
                       options: .withoutOverwriting)
    }

    static func hasPreSchemePreferences(in domain: [String: Any]) -> Bool {
        if domain[AppStorage.remoteControlModeKey] != nil || domain[AppStorage.inputTriggerKeyKey] != nil { return true }
        return SupportedRemoteID.allCases.contains { remote in
            RemoteProfiles.buttons(for: remote).contains { button in
                let suffix = remote.rawValue + "." + button.id
                return domain["remoteMapping." + suffix] != nil || domain["remoteCustomMapping." + suffix] != nil
            }
        }
    }

    @MainActor
    static func readPreSchemePreferences(defaults: UserDefaults) -> SchemeArchiveRead {
        let mode = LegacyControlMode(rawValue: defaults.string(forKey: AppStorage.remoteControlModeKey) ?? "") ?? .codex
        let trigger = preSchemeTrigger(defaults.string(forKey: AppStorage.inputTriggerKeyKey))
        let voice = SchemeBinding.shortcut(ShortcutRecordingSupport.make(keyCode: trigger.keyCode, flags: []))
        var notices: [String] = []
        let legacy = initialBindings { remote, button in
            guard button.remappable else { return .disabled }
            if button.voiceControlled { return voice }
            let key = remote.rawValue + "." + button.id
            let target = defaults.string(forKey: "remoteMapping." + key)
            if target == "custom" {
                guard let data = defaults.data(forKey: "remoteCustomMapping." + key),
                      let shortcut = try? JSONDecoder().decode(RemoteCustomShortcut.self, from: data), ShortcutRecordingSupport.isStructurallyValid(shortcut)
                else { return .disabled }
                return .shortcut(ShortcutRecordingSupport.make(keyCode: shortcut.keyCode, flags: CGEventFlags(rawValue: shortcut.flags)))
            }
            if target == "sleep" {
                notices.append(button.title + "：" + L10n.key("旧睡眠脚本已停用，请重新绑定。"))
                return .disabled
            }
            if let target, let binding = preSchemeBinding(target) { return binding }
            return chromecastPreferenceDefaults[button.id].flatMap(preSchemeBinding) ?? .disabled
        }
        let archive = RemoteSchemeArchive.starter(enabled: mode == .global ? .global : .codex) { preset in
            preset == .global || preset == .codex ? legacy : RemoteSchemeStore.defaultBindings(preset: preset)
        }
        return SchemeArchiveRead(archive: archive, requiresRewrite: false, notices: notices)
    }

    private static let legacyTriggerAliases: [String: KeyboardModifier] = [
        "option": .leftOption, "command": .rightCommand, "control": .leftControl, "shift": .leftShift,
    ]

    private static func preSchemeTrigger(_ raw: String?) -> KeyboardModifier {
        guard let raw else { return .leftOption }
        return KeyboardModifier(rawValue: raw) ?? legacyTriggerAliases[raw] ?? .leftOption
    }

    // Preferences before named schemes used these defaults, not today's global preset.
    private static let chromecastPreferenceDefaults = [
        "03": "arrowUp", "04": "arrowDown", "05": "arrowLeft", "06": "arrowRight",
        "07": "returnKey", "0B": "escape", "0A": "showDesktop", "08": "mute",
        "0C": "volumeUp", "0D": "volumeDown",
    ]

    private static func preSchemeBinding(_ target: String) -> SchemeBinding? {
        switch target {
        case "disabled", "doubaoVoice": return .disabled
        default: break
        }
        if let action = LegacySchemeAction(rawValue: target) { return action.binding }
        guard let code = legacyVirtualKeys[target] else { return nil }
        let key = ShortcutRecordingSupport.make(keyCode: UInt16(code), flags: target.hasPrefix("command") ? .maskCommand : [])
        return ShortcutRecordingSupport.isStructurallyValid(key) ? .shortcut(key) : .disabled
    }

    private static let legacyVirtualKeys = [
        "arrowUp": kVK_UpArrow, "arrowDown": kVK_DownArrow, "arrowLeft": kVK_LeftArrow, "arrowRight": kVK_RightArrow,
        "returnKey": kVK_Return, "escape": kVK_Escape, "deleteBackward": kVK_Delete, "tab": kVK_Tab,
        "space": kVK_Space, "home": kVK_Home, "end": kVK_End, "pageUp": kVK_PageUp, "pageDown": kVK_PageDown,
        "commandC": kVK_ANSI_C, "commandV": kVK_ANSI_V, "commandZ": kVK_ANSI_Z,
    ]

    private static func initialBindings(_ make: (SupportedRemoteID, RemoteButtonDefinition) -> SchemeBinding) -> [String: [String: SchemeBinding]] {
        Dictionary(uniqueKeysWithValues: SupportedRemoteID.allCases.map { remote in
            (remote.rawValue, Dictionary(uniqueKeysWithValues: RemoteProfiles.buttons(for: remote).map { ($0.id, make(remote, $0)) }))
        })
    }

    private struct CurrentShape: Decodable {
        let schemes: [Scheme]
        struct Scheme: Decodable {
            let hasRetiredFields: Bool
            private enum CodingKeys: String, CodingKey { case microphone }
            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                hasRetiredFields = container.contains(.microphone)
            }
        }
    }
    private struct V4Archive: Codable { let version: Int; let schemes: [RemoteScheme] }
    private struct LegacyArchive: Decodable { let version: Int; let schemes: [LegacyScheme] }
    private struct LegacyScheme: Decodable {
        let id: UUID
        let name: String
        let scope: RemoteScheme.Scope
        let enabled: Bool
        let preset: RemoteScheme.Preset?
        let bindings: [String: [String: LegacyBinding]]
        let microphone: [String: LegacyMicrophone]?
    }
    private struct LegacyMicrophone: Decodable { let enabled: Bool; let mode: LegacyMode }
    private enum LegacyMode: String, Decodable { case toggle, hold }
    private enum LegacyBinding: Decodable {
        case inherit, disabled
        case shortcut(RemoteCustomShortcut)
        case media(SystemMediaShortcut)
        case system(LegacySchemeAction)
        case voice(RemoteCustomShortcut, LegacyMode)
    }
}

/// Data conversion only. No methods that post input, run scripts or start audio.
private enum LegacySchemeAction: String, Decodable {
    case volumeUp, volumeDown, mute, playPause, showDesktop, spotlight, lockScreen, sleep, appSwitcher

    var binding: SchemeBinding? {
        switch self {
        case .volumeUp: return .media(SystemMediaShortcut(key: .volumeUp))
        case .volumeDown: return .media(SystemMediaShortcut(key: .volumeDown))
        case .mute: return .media(SystemMediaShortcut(key: .mute))
        case .playPause: return .media(SystemMediaShortcut(key: .playPause))
        case .showDesktop: return key(0x67, .maskSecondaryFn)
        case .spotlight: return key(0x31, .maskCommand)
        case .lockScreen: return key(0x0C, [.maskControl, .maskCommand])
        case .appSwitcher: return key(0x30, .maskCommand)
        case .sleep: return nil
        }
    }
    private func key(_ code: UInt16, _ flags: CGEventFlags = []) -> SchemeBinding {
        .shortcut(ShortcutRecordingSupport.make(keyCode: code, flags: flags))
    }
}

private enum LegacyControlMode: String { case codex, global }
