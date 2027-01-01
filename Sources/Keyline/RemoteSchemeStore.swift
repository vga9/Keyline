import Darwin
import Foundation
import Combine
import CoreGraphics

struct SchemeBackupCandidate: Identifiable, Equatable {
    enum Origin: Equatable {
        case preferenceKey(String)
        case file(URL)
    }
    let id: String
    let name: String
    let data: Data
    let origin: Origin
}

@MainActor
final class RemoteSchemeStore: ObservableObject {
    nonisolated static let storageKey = "remoteSchemes.v1"
    static let duplicateNameError = "已有同名方案"
    @Published private var archive = RemoteSchemeArchive(schemes: [])
    var schemes: [RemoteScheme] { archive.schemes }
    @Published private(set) var error: String?
    @Published private var loadFailureReason: String?
    var loadError: String? {
        loadFailureReason.map {
            String(format: L10n.key("无法读取方案，原始数据已保留：%@"), L10n.key($0))
        }
    }
    @Published private(set) var normalizationNotices: [String] = []
    @Published private(set) var canUndo = false
    @Published private(set) var revision = 0
    var onWillChange: (() -> Void)?
    var onDidChange: (() -> Void)?
    private var history: [RemoteSchemeArchive] = []
    private let defaults: UserDefaults
    private let preferenceDomain: String
    private let persist: (Data) throws -> Void
    private let backup: ((Data) throws -> Void)?
    private let backupDirectory: URL?
    private var readOnly = false
    private var startedWithoutStoredLibrary = false

    init(defaults: UserDefaults = .standard,
         preferenceDomain: String = Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName,
         persist: ((Data) throws -> Void)? = nil, backup: ((Data) throws -> Void)? = nil,
         backupDirectory: URL? = nil) {
        self.defaults = defaults
        self.preferenceDomain = preferenceDomain
        self.backup = backup
        self.backupDirectory = backupDirectory ?? (defaults === UserDefaults.standard ? SchemeArchiveCodec.backupDirectory : nil)
        self.persist = persist ?? {
            defaults.set($0, forKey: Self.storageKey)
        }
        do {
            try loadInitialFromStorage()
        } catch {
            recordLoadFailure(error)
        }
    }

    private func loadInitialFromStorage() throws {
        if let stored = defaults.object(forKey: Self.storageKey) {
            try loadStoredLibrary(stored)
        } else {
            startedWithoutStoredLibrary = true
            try initializeStarterLibrary()
            startedWithoutStoredLibrary = false
        }
    }

    private func initializeStarterLibrary() throws {
        // Registered or unrelated preferences cannot make a fresh install a migration.
        let domain = defaults.persistentDomain(forName: preferenceDomain) ?? [:]
        let result: SchemeArchiveRead
        if SchemeArchiveCodec.hasPreSchemePreferences(in: domain) {
            result = SchemeArchiveCodec.readPreSchemePreferences(defaults: defaults)
        } else {
            result = SchemeArchiveRead(archive: .starter(enabled: .global, bindings: Self.defaultBindings(preset:)),
                                       requiresRewrite: false, notices: [])
        }
        try self.persist(SchemeArchiveCodec.encodeLibrary(result.archive))
        archive = result.archive
        normalizationNotices = result.notices
    }

    private func loadStoredLibrary(_ stored: Any) throws {
        guard let data = stored as? Data else { throw SchemeStoreError.invalid("方案数据类型无效") }
        let result = try SchemeArchiveCodec.decodeLibrary(data)
        if result.requiresRewrite {
            let canonicalData = try SchemeArchiveCodec.encodeLibrary(result.archive)
            if let backup { try backup(data) }
            else { try SchemeArchiveCodec.preserveOriginal(data, defaults: defaults) }
            try self.persist(canonicalData)
        } else {
            try Self.validate(result.archive, requireGlobal: true)
        }
        archive = result.archive
        normalizationNotices = result.notices
    }

    private func recordLoadFailure(_ error: Error) {
        // Never silently replace a damaged/newer library with defaults.
        if error is DecodingError {
            loadFailureReason = "方案文件损坏或无法解析"
        } else {
            loadFailureReason = (error as? SchemeStoreError)?.localizedDescription ?? "无法备份或保存方案库"
        }
        self.error = loadError
        readOnly = true
    }

    /// Re-reads the stored library after an explicit user retry. Never writes
    /// or replaces the original bytes when the library is still unreadable.
    @discardableResult
    func retryLoad() -> Bool {
        do {
            if let stored = defaults.object(forKey: Self.storageKey) {
                try loadStoredLibrary(stored)
                startedWithoutStoredLibrary = false
            } else if startedWithoutStoredLibrary {
                try initializeStarterLibrary()
                startedWithoutStoredLibrary = false
            } else {
                throw SchemeStoreError.invalid("未找到方案数据")
            }
            loadFailureReason = nil
            readOnly = false
            error = nil
            history = []
            canUndo = false
            revision += 1
            onDidChange?()
            return true
        } catch {
            recordLoadFailure(error)
            return false
        }
    }

    /// Only fully decodable, valid backups (including older schemas that
    /// migrate cleanly) are offered for explicit recovery.
    func availableBackups() -> [SchemeBackupCandidate] {
        var candidates: [SchemeBackupCandidate] = []
        let keys = defaults.dictionaryRepresentation().keys
            .filter { $0.hasPrefix("remoteSchemes.beforeV") || $0.hasPrefix("remoteSchemes.recovery.") }
            .sorted(by: >)
        for key in keys {
            guard let data = defaults.data(forKey: key) else { continue }
            candidates.append(SchemeBackupCandidate(id: "preference:\(key)", name: key,
                                                    data: data, origin: .preferenceKey(key)))
        }
        if let directory = backupDirectory {
            let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
            let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys),
                                                                      options: [.skipsHiddenFiles])) ?? []
            let sorted = files.compactMap { url -> (URL, Date)? in
                guard url.lastPathComponent.hasPrefix("schemes-before-keyline-"),
                      url.pathExtension == "json",
                      let values = try? url.resourceValues(forKeys: keys),
                      values.isRegularFile == true, values.isSymbolicLink != true else { return nil }
                return (url, values.contentModificationDate ?? .distantPast)
            }.sorted { $0.1 > $1.1 }
            for (url, _) in sorted.prefix(20) {
                var info = stat()
                guard url.path.withCString({ lstat($0, &info) }) == 0,
                      (info.st_mode & S_IFMT) == S_IFREG,
                      info.st_size > 0, info.st_size <= off_t(SchemeArchiveCodec.maximumLibrarySize),
                      let data = try? Data(contentsOf: url) else { continue }
                candidates.append(SchemeBackupCandidate(id: "file:\(url.path)", name: url.lastPathComponent,
                                                        data: data, origin: .file(url)))
            }
        }
        return candidates.filter { (try? decodeBackup($0.data)) != nil }
    }

    private func decodeBackup(_ data: Data) throws -> SchemeArchiveRead {
        let result = try SchemeArchiveCodec.decodeLibrary(data)
        _ = try SchemeArchiveCodec.encodeLibrary(result.archive)
        return result
    }

    /// Explicit recovery from a verified backup. The unreadable original is
    /// backed up first under a new unique name/key; any failure leaves the
    /// original bytes and read-only state untouched.
    @discardableResult
    func restoreBackup(_ candidate: SchemeBackupCandidate) -> Bool {
        guard readOnly else {
            error = "当前方案库可正常读取，无需恢复备份"
            return false
        }
        do {
            let restored = try decodeBackup(candidate.data)
            let canonicalData = try SchemeArchiveCodec.encodeLibrary(restored.archive)
            try preserveCurrentBeforeRecovery()
            try persist(canonicalData)
            archive = restored.archive
            normalizationNotices = restored.notices
            loadFailureReason = nil
            readOnly = false
            error = nil
            history = []
            canUndo = false
            revision += 1
            onDidChange?()
            return true
        } catch {
            self.error = "恢复备份失败，原始数据已保留。"
            return false
        }
    }

    private func preserveCurrentBeforeRecovery() throws {
        guard let stored = defaults.object(forKey: Self.storageKey) else { return }
        guard let data = stored as? Data else {
            throw SchemeStoreError.persistence("原始方案数据类型无法备份")
        }
        if let backup {
            try backup(data)
            return
        }
        if let directory = backupDirectory {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appendingPathComponent("schemes-recovery-backup-\(UUID().uuidString).json")
            try data.write(to: url, options: [.withoutOverwriting])
        } else {
            var key = "remoteSchemes.recovery.\(UUID().uuidString)"
            while defaults.object(forKey: key) != nil {
                key = "remoteSchemes.recovery.\(UUID().uuidString)"
            }
            defaults.set(data, forKey: key)
            guard defaults.data(forKey: key) == data else {
                throw SchemeStoreError.persistence("无法备份当前方案数据")
            }
        }
    }

    var global: RemoteScheme? { scheme(archive.selectedDefaultID) }
    var builtInDefault: RemoteScheme? { scheme(archive.builtInDefaultID) }
    func isBuiltInDefault(_ id: UUID) -> Bool { id == archive.builtInDefaultID }
    func canDelete(_ id: UUID) -> Bool { scheme(id) != nil && !isBuiltInDefault(id) }
    func scheme(_ id: UUID?) -> RemoteScheme? { schemes.first { $0.id == id } }
    func activeApplication(_ bundleIdentifier: String?) -> RemoteScheme? {
        guard let bundleIdentifier else { return nil }
        return schemes.first { $0.enabled && $0.scope.bundleIdentifier == bundleIdentifier }
    }
    func activeScheme(for bundleIdentifier: String?) -> RemoteScheme? {
        activeApplication(bundleIdentifier) ?? (global?.enabled == true ? global : nil)
    }
    func hasActiveScheme(bundleIdentifier: String?) -> Bool {
        activeScheme(for: bundleIdentifier) != nil
    }
    /// No implicit OS/native scheme exists. Only an enabled stored scheme may dispatch.
    func activityTitle(for bundleIdentifier: String?, remote: SupportedRemoteID) -> String {
        guard let scheme = activeScheme(for: bundleIdentifier) else {
            return "当前无匹配方案 · 按键已停用"
        }
        let actionable = RemoteProfiles.buttons(for: remote).filter(\.remappable).contains {
            resolve(remote: remote, button: $0.id, bundleIdentifier: bundleIdentifier) != .disabled
        }
        return "当前生效：\(scheme.displayName)" + (actionable ? "" : " · 未设置有效绑定")
    }
    func resolve(remote: SupportedRemoteID, button: String, bundleIdentifier: String?) -> SchemeResolution {
        let app = activeApplication(bundleIdentifier)
        let binding: SchemeBinding
        if let app {
            let local = app.binding(button, remote: remote)
            if local != .inherit { binding = local }
            else if let global, global.enabled { binding = global.binding(button, remote: remote) }
            else { return .disabled }
        } else if let global, global.enabled { binding = global.binding(button, remote: remote) }
        else { return .disabled }
        switch binding {
        case .inherit: return .disabled
        case .disabled: return .disabled
        case let .shortcut(key): return .shortcut(key)
        case let .media(key): return .media(key)
        }
    }

    func conflictingScheme(for scheme: RemoteScheme) -> RemoteScheme? {
        guard let bundle = scheme.scope.bundleIdentifier else { return nil }
        return schemes.first { $0.id != scheme.id && $0.enabled && $0.scope.bundleIdentifier == bundle }
    }

    @discardableResult
    func update(_ id: UUID, _ edit: (inout RemoteScheme) -> Void) -> Bool {
        guard let index = schemes.firstIndex(where: { $0.id == id }) else { return false }
        var candidate = archive
        edit(&candidate.schemes[index])
        let previous = schemes[index]
        let edited = candidate.schemes[index]
        // Scope/preset/identity are immutable through the edit API.
        guard edited.id == id, edited.scope == previous.scope, edited.preset == previous.preset else {
            error = "不能修改方案的应用范围"; return false
        }
        if edited.name != previous.name {
            let name = Self.trimName(edited.name)
            if name == Self.trimName(previous.name) || name == previous.displayName {
                candidate.schemes[index].name = previous.name
            } else {
                guard !name.isEmpty else { error = "方案名称不能为空"; return false }
                let occupied = occupiedNames(excluding: id)
                guard !occupied.contains(name), !occupied.contains(previous.displayName(for: name)) else {
                    error = Self.duplicateNameError; return false
                }
                candidate.schemes[index].name = name
            }
        }
        if edited.isGlobal && edited.enabled && id != archive.selectedDefaultID {
            if let oldIndex = schemes.firstIndex(where: { $0.id == archive.selectedDefaultID }) {
                candidate.schemes[oldIndex].enabled = false
            }
            candidate.selectedDefaultID = id
        }
        return commit(candidate)
    }
    @discardableResult
    func associateApplication(_ id: UUID, bundleIdentifier: String, name: String) -> Bool {
        guard let index = schemes.firstIndex(where: { $0.id == id }), !schemes[index].isGlobal else {
            error = "默认方案不能关联单个应用"; return false
        }
        var candidate = archive
        candidate.schemes[index].scope = .application(bundleIdentifier: bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines), name: name.trimmingCharacters(in: .whitespacesAndNewlines))
        // Same commit validation: an enabled profile may not displace another.
        return commit(candidate)
    }
    @discardableResult
    func setBinding(_ binding: SchemeBinding, button: String, remote: SupportedRemoteID, scheme id: UUID) -> Bool {
        guard RemoteProfiles.buttons(for: remote).contains(where: { $0.id == button && $0.remappable }) else {
            error = "该按键由遥控器控制"; return false
        }
        return update(id) { $0.bindings[remote.rawValue, default: [:]][button] = binding }
    }
    @discardableResult
    func create(name: String, scope: RemoteScheme.Scope) -> UUID? {
        guard scope != .global else { error = "请从已有默认方案复制"; return nil }
        let name = Self.trimName(name)
        guard !occupiedNames().contains(name) else { error = Self.duplicateNameError; return nil }
        return insert(name: name, scope: scope, bindings: [:])
    }

    @discardableResult
    func duplicate(_ id: UUID) -> UUID? {
        guard let source = scheme(id) else { return nil }
        let suffix = L10n.key(RemoteScheme.copySuffixKey)
        let name = availableName(base: source.displayName, suffix: suffix)
        return insert(name: name, scope: source.scope, bindings: source.bindings)
    }

    func availableName(base: String, suffix: String = "", alsoOccupied: Set<String> = []) -> String {
        let occupied = occupiedNames().union(alsoOccupied)
        for number in 0...occupied.count {
            let ending = suffix + (number == 0 ? "" : " \(number)")
            let name = Self.trimName(String(base.prefix(RemoteScheme.maximumNameLength - ending.count))) + ending
            if !occupied.contains(name) { return name }
        }
        preconditionFailure("Every numbered candidate was occupied")
    }

    private static func trimName(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func occupiedNames(excluding id: UUID? = nil) -> Set<String> {
        Set(schemes.filter { $0.id != id }.flatMap { [Self.trimName($0.name), Self.trimName($0.displayName)] })
    }

    private func insert(name: String, scope: RemoteScheme.Scope, bindings: [String: [String: SchemeBinding]]) -> UUID? {
        let id = UUID()
        var candidate = archive
        candidate.schemes.append(RemoteScheme(id: id, name: name, scope: scope, enabled: false, preset: nil, bindings: bindings))
        return commit(candidate) ? id : nil
    }

    @discardableResult
    func delete(_ id: UUID) -> Bool {
        guard canDelete(id) else { error = "内置默认方案不能删除"; return false }
        var candidate = archive
        if candidate.selectedDefaultID == id,
           let builtInIndex = schemes.firstIndex(where: { $0.id == candidate.builtInDefaultID }) {
            candidate.selectedDefaultID = candidate.builtInDefaultID
            candidate.schemes[builtInIndex].enabled = global?.enabled == true
        }
        candidate.schemes.removeAll { $0.id == id }
        return commit(candidate)
    }
    @discardableResult
    func clear(_ id: UUID) -> Bool {
        update(id) { $0.bindings = Self.bindings { _, _ in .disabled } }
    }
    @discardableResult
    func reset(_ id: UUID) -> Bool {
        guard let preset = scheme(id)?.preset else { return false }
        return update(id) { $0.bindings = Self.defaultBindings(preset: preset) }
    }
    func inheritAllBindings(_ id: UUID) -> Bool {
        update(id) { $0.bindings = [:] }
    }
    @discardableResult
    func undo() -> Bool {
        guard let prior = history.last else { return false }
        guard save(prior) else { return false }
        history.removeLast(); canUndo = !history.isEmpty
        return true
    }
    func dismissError() { error = nil }
    func dismissNormalizationNotices() { normalizationNotices = [] }
    func exportScheme(_ id: UUID) throws -> Data {
        guard let scheme = scheme(id) else { throw SchemeStoreError.invalid("方案不存在") }
        return try SchemeArchiveCodec.encodeTransfer(scheme)
    }
    /// Validation-only preview: identical schema and safety checks, no persistence or callbacks.
    static func previewImport(_ data: Data) throws -> [RemoteScheme] {
        return try previewImportResult(data).archive.schemes
    }
    static func previewImportResult(_ data: Data) throws -> SchemeArchiveRead {
        var result = try SchemeArchiveCodec.decodeTransfer(data)
        for index in result.archive.schemes.indices { result.archive.schemes[index].enabled = false }
        try validate(result.archive, requireGlobal: false)
        return result
    }
    enum ImportImpact: Equatable {
        case addsApplicationSchemes
        case addsDefaultCopy(UUID)
    }

    func importFile(_ url: URL) -> ImportImpact? {
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: SchemeArchiveCodec.maximumTransferSize + 1) ?? Data()
            return importArchive(data)
        } catch {
            self.error = error.localizedDescription
            return nil
        }
    }

    @discardableResult
    func importData(_ data: Data) -> Bool {
        importArchive(data) != nil
    }

    private func importArchive(_ data: Data) -> ImportImpact? {
        do {
            let result = try Self.previewImportResult(data)
            let imported = result.archive.schemes
            let batchNames = Set(imported.flatMap { [Self.trimName($0.name), Self.trimName($0.displayName)] })
            var candidate = archive
            var defaultCopyID: UUID?
            for var item in imported {
                item.id = UUID()
                item.enabled = false
                // Imported templates are not trusted as built-ins; labels are display-only.
                item.preset = nil
                item.bindings = Self.canonicalBindings(item.bindings)
                if item.isGlobal {
                    let suffix = L10n.key(RemoteScheme.copySuffixKey)
                    item.name = availableName(base: item.displayName, suffix: suffix, alsoOccupied: batchNames)
                    defaultCopyID = item.id
                }
                candidate.schemes.append(item)
            }
            guard commit(candidate) else { return nil }
            normalizationNotices = result.notices
            if let defaultCopyID { return .addsDefaultCopy(defaultCopyID) }
            return .addsApplicationSchemes
        } catch { self.error = "导入失败：\(error.localizedDescription)"; return nil }
    }

    private func commit(_ candidate: RemoteSchemeArchive) -> Bool {
        guard candidate != archive else { error = nil; return true }
        let prior = archive
        guard save(candidate) else { return false }
        history.append(prior)
        if history.count > 32 { history.removeFirst() }
        canUndo = true
        return true
    }
    private func save(_ candidate: RemoteSchemeArchive) -> Bool {
        guard !readOnly else { error = "方案库无法读取，原始数据已保留，请从备份恢复后重启。"; return false }
        do {
            let data = try SchemeArchiveCodec.encodeLibrary(candidate)
            try persist(data)
            onWillChange?()
            archive = candidate; revision += 1; error = nil
            onDidChange?()
            return true
        } catch { self.error = error.localizedDescription; return false }
    }

    static func validate(_ archive: RemoteSchemeArchive, requireGlobal: Bool) throws {
        guard archive.version == RemoteSchemeArchive.currentVersion else { throw SchemeStoreError.invalid("不支持的方案文件版本") }
        guard !archive.schemes.isEmpty, archive.schemes.count <= 500,
              Set(archive.schemes.map(\.id)).count == archive.schemes.count
        else { throw SchemeStoreError.invalid("方案数量或标识无效") }
        let defaults = archive.schemes.filter(\.isGlobal)
        if requireGlobal {
            guard defaults.contains(where: { $0.id == archive.builtInDefaultID }),
                  defaults.contains(where: { $0.id == archive.selectedDefaultID }),
                  defaults.allSatisfy({ !$0.enabled || $0.id == archive.selectedDefaultID }) else {
                throw SchemeStoreError.invalid("默认方案状态无效")
            }
        } else if defaults.count > 1 {
            throw SchemeStoreError.invalid("导入文件只能包含一个默认方案")
        }
        var enabledBundles = Set<String>()
        for scheme in archive.schemes {
            guard !scheme.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, scheme.name.count <= RemoteScheme.maximumNameLength else {
                throw SchemeStoreError.invalid("方案名称需要 1–80 个字符")
            }
            if case let .application(bundle, name) = scheme.scope {
                guard isValidBundleIdentifier(bundle), !name.isEmpty, name.count <= 120 else {
                    throw SchemeStoreError.invalid("应用标识或名称无效")
                }
                if scheme.enabled, !enabledBundles.insert(bundle).inserted {
                    throw SchemeStoreError.conflict("该应用已有启用方案，请先停用原方案")
                }
            }
            for (remoteID, keys) in scheme.bindings {
                guard let remote = SupportedRemoteID(rawValue: remoteID) else { continue }
                for (id, binding) in keys {
                    guard let button = RemoteProfiles.button(id: id, for: remote) else {
                        throw SchemeStoreError.invalid("未知遥控器按键")
                    }
                    if !button.remappable, binding != .disabled { throw SchemeStoreError.invalid("硬件按键不可绑定") }
                    switch binding {
                    case .inherit:
                        if scheme.isGlobal { throw SchemeStoreError.invalid("默认方案不能继承自身") }
                    case .disabled: break
                    case let .media(key):
                        guard key.isValid else { throw SchemeStoreError.invalid("系统媒体键绑定无效") }
                    case let .shortcut(key):
                        guard validShortcut(key) else { throw SchemeStoreError.invalid("按键数据无效，请重新录入。") }
                    }
                }
            }
        }
    }
    nonisolated static func isValidBundleIdentifier(_ id: String) -> Bool {
        id.utf8.count <= 255 && id.range(of: "\\A[A-Za-z0-9-]+(?:\\.[A-Za-z0-9-]+)+\\z", options: .regularExpression) != nil
    }
    private static func validShortcut(_ key: RemoteCustomShortcut) -> Bool {
        guard !key.label.isEmpty, key.label.count <= 128 else { return false }
        return ShortcutRecordingSupport.isStructurallyValid(key)
    }
    private static func canonicalBindings(_ bindings: [String: [String: SchemeBinding]]) -> [String: [String: SchemeBinding]] {
        bindings.mapValues { keys in keys.mapValues { binding in
            switch binding {
            case let .shortcut(key): .shortcut(ShortcutRecordingSupport.make(keyCode: key.keyCode, flags: CGEventFlags(rawValue: key.flags)))
            default: binding
            }
        } }
    }
    private static func bindings(_ make: (SupportedRemoteID, RemoteButtonDefinition) -> SchemeBinding) -> [String: [String: SchemeBinding]] {
        Dictionary(uniqueKeysWithValues: SupportedRemoteID.allCases.map { remote in
            (remote.rawValue, Dictionary(uniqueKeysWithValues: RemoteProfiles.buttons(for: remote).map { ($0.id, make(remote, $0)) }))
        })
    }
    static func defaultBindings(preset: RemoteScheme.Preset) -> [String: [String: SchemeBinding]] {
        func key(_ code: UInt16, _ flags: CGEventFlags = []) -> SchemeBinding {
            .shortcut(ShortcutRecordingSupport.make(keyCode: code, flags: flags))
        }
        return bindings { remote, button in
            guard button.remappable else { return .disabled }
            // WeRead is retired; keep existing archives readable without inventing commands.
            if preset == .weread { return .inherit }
            // User-supplied 听小灶.json: preserve target key identity and modifier sides.
            // Unspecified buttons inherit Global exactly as in the exported scheme.
            if preset == .tingxiaozao {
                switch button.id {
                case "01": return key(33)
                case "08": return key(7)
                case "0A": return key(49)
                case "0B": return key(17, CGEventFlags(rawValue: 1179658))
                case "0E": return key(3)
                case "0F": return key(1)
                case "11": return key(30)
                case "voice": return key(63)
                default: return .inherit
                }
            }
            let isPrevious = remote == .chromecast && button.id == "0E"
            let isNext = remote == .chromecast && button.id == "0F"
            if button.voiceControlled { return key(63) }
            if preset == .codex {
                if isPrevious { return key(48, [.maskControl, .maskShift]) }
                if isNext { return key(48, .maskControl) }
                if ["03", "k52"].contains(button.id) { return key(116) }
                if ["04", "k51"].contains(button.id) { return key(121) }
                if button.id == "11" { return key(45, .maskCommand) }
                return .inherit
            }
            if preset == .browser {
                if isPrevious { return key(33, [.maskCommand, .maskShift]) }
                if isNext { return key(30, [.maskCommand, .maskShift]) }
                if button.id == "11" { return key(37, .maskCommand) }
                if ["0B", "c224"].contains(button.id) { return key(33, .maskCommand) }
                return .inherit
            }
            // Reference default scheme (version 4 export): keep explicit
            // modifier sides and media key identities byte-for-byte.
            if isPrevious { return key(48, CGEventFlags(rawValue: 393219)) }
            if isNext { return key(48, CGEventFlags(rawValue: 262145)) }
            if button.id == "11" { return key(9, CGEventFlags(rawValue: 1048584)) }
            if button.id == "0A" { return key(36) }
            switch button.id {
            case "01": return key(8, CGEventFlags(rawValue: 1048584))
            case "03": return key(126)
            case "04": return key(125)
            case "05": return key(123)
            case "06": return key(124)
            case "07": return .media(SystemMediaShortcut(key: .playPause))
            case "0B": return key(53)
            case "08": return .media(SystemMediaShortcut(key: .mute))
            case "0C": return .media(SystemMediaShortcut(key: .volumeUp))
            case "0D": return .media(SystemMediaShortcut(key: .volumeDown))
            default: return .disabled
            }
        }
    }

}
