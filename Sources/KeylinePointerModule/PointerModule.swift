import AppKit
import CryptoKit
import Foundation

/// Optional external configuration lifecycle. No dependency on KeylineInput,
/// schemes, recorded shortcuts, remote hardware or audio. The CLI uses this same interface.
public struct PointerConfiguration: Codable, Equatable {
    public enum Signals: String, Codable, CaseIterable { case functionKeys, hyper }
    public var enabled = false
    public var hostInstance: String?
    public var hostBundlePath: String?
    public var speed = 420.0
    public var signals: Signals = .functionKeys
    public var excludedApplications = ["local.keyline.mac"]
    public var revision = UUID().uuidString
    public var uninstall = false
    public init() {}
}
public struct PointerState: Codable {
    public var timestamp: Double
    public var pid: Int32
    public var revision: String
    public var enabled: Bool
    public var stopped: Bool
    public var tap: Bool
    public var held: Int
    public var mouse: Int
    public var accessibility: Bool
    public var secureInput: Bool
    public var excluded: Bool
    public var version: String
    public var instance: String?
    public var controlProtocol: Int?
    public var revoked: Bool?
    /// Count of accepted key events, not key codes or captured input. Older hosts may omit it.
    public var keys: Int?
}
public struct PointerManifest: Codable {
    public let format: Int
    public let identifier: String
    public let version: String
    public let sha256: String
    public let inputsSHA256: String?
}
private struct Receipt: Codable {
    let manifest: PointerManifest
    let insertion: String
    let createdInit: Bool
}
public struct PointerInputGroup: Codable, Equatable, Identifiable {
    public struct Input: Codable, Equatable, Identifiable {
        public var id: String { action }
        public let action: String
        public let label: String
        public let keyCode: UInt16
        public let display: String
    }
    public let id: PointerConfiguration.Signals
    public let title: String
    public let inputs: [Input]
}

public enum PointerCondition: Equatable {
    case absent, incompatible, unloaded, waiting, active, disabled, permission, secureInput, excluded, stopped
    public var message: String {
        switch self {
        case .absent: "未安装模块"
        case .incompatible: "模块需要更新"
        case .unloaded: "模块未加载"
        case .waiting: "等待模块应用配置"
        case .active: "转换已启用"
        case .disabled: "转换已停用"
        case .permission: "请为 Hammerspoon 开启辅助功能权限"
        case .secureInput: "安全输入期间暂停"
        case .excluded: "当前应用中暂停转换"
        case .stopped: "转换未运行"
        }
    }
}

public enum PointerConnection: Equatable {
    case awaitingPermission(instance: String)
    case enabled
}

public enum PointerSetup: Equatable {
    case prepare, load, authorize, ready
}

public struct PointerSnapshot {
    public let installed: Bool
    public let version: String
    public let configuration: PointerConfiguration?
    public let state: PointerState?
    public let condition: PointerCondition

    public var setup: PointerSetup {
        guard installed else { return .prepare }
        guard let state, state.version == version, state.controlProtocol == 2,
              !state.stopped, state.instance?.isEmpty == false else { return .load }
        return state.accessibility ? .ready : .authorize
    }
}

public enum PointerModuleError: Error, LocalizedError {
    case unsafe(String), notInstalled, notStopped
    public var errorDescription: String? {
        switch self {
        case .unsafe(let message): message
        case .notInstalled: "Module is not installed."
        case .notStopped: "Cannot confirm the module released its inputs. Quit Hammerspoon and retry; other scripts will not be removed."
        }
    }
}
public final class PointerModule {
    private static let operationLock = NSLock()
    public static let identifier = "org.keyline.hammerspoon-pointer"
    public static let block = """
    -- BEGIN KEYLINE POINTER MODULE v1
    do
      local path = hs.configdir .. '/keyline-pointer/module.lua'
      local file = io.open(path, 'r')
      if file then
        file:close()
        if KeylinePointer then
          if KeylinePointer.shutdown then KeylinePointer.shutdown() elseif KeylinePointer.stop then KeylinePointer.stop() end
        end
        KeylinePointer = dofile(path)
      end
    end
    -- END KEYLINE POINTER MODULE v1
    """ + "\n"
    private static let oldBlock = block.replacingOccurrences(of:
        "if KeylinePointer then\n      if KeylinePointer.shutdown then KeylinePointer.shutdown() elseif KeylinePointer.stop then KeylinePointer.stop() end\n    end",
        with: "if KeylinePointer and KeylinePointer.stop then KeylinePointer.stop() end")
    public let root: URL
    public var directory: URL { root.appendingPathComponent("keyline-pointer", isDirectory: true) }
    private var initFile: URL { root.appendingPathComponent("init.lua") }
    private let fm = FileManager.default
    private let hammerspoonRunning: () -> Bool
    private let loadRuntime: (URL) throws -> Void
    private let reopenRuntime: (URL, pid_t, () -> Bool) throws -> Void
    private let matchesHost: (pid_t, URL) -> Bool
    private let acknowledgementTimeout: TimeInterval
    private let hostApplication: () -> URL?
    public init(root: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".hammerspoon"),
                hammerspoonRunning: @escaping () -> Bool = {
                    !NSRunningApplication.runningApplications(withBundleIdentifier: "org.hammerspoon.Hammerspoon").isEmpty
                }, loadRuntime: ((URL) throws -> Void)? = nil,
                acknowledgementTimeout: TimeInterval = 4, hostApplication: (() -> URL?)? = nil,
                reopenRuntime: ((URL, pid_t, () -> Bool) throws -> Void)? = nil,
                matchesHost: ((pid_t, URL) -> Bool)? = nil) {
        self.hostApplication = hostApplication ?? PointerHost.applicationURL
        self.loadRuntime = loadRuntime ?? PointerHost.load
        self.reopenRuntime = reopenRuntime ?? PointerHost.reopen
        self.matchesHost = matchesHost ?? PointerHost.matchesHost
        self.acknowledgementTimeout = acknowledgementTimeout
        self.root = root.standardizedFileURL
        self.hammerspoonRunning = hammerspoonRunning
    }
    public static let hostInstallStagingDirectoryName = PointerHost.installStagingDirectoryName
    public static var hostAvailability: PointerHostAvailability { PointerHost.availability() }
    public var installed: Bool { fm.fileExists(atPath: directory.appendingPathComponent("receipt.json").path) }
    public func configuration() throws -> PointerConfiguration {
        guard installed else { throw PointerModuleError.notInstalled }
        var value = try read(PointerConfiguration.self, "config.json")
        value.excludedApplications = PointerIdentityCompatibility.exclusions(value.excludedApplications)
        return value
    }
    public func state() -> PointerState? {
        guard let value = try? read(PointerState.self, "state.json"), value.pid > 1,
              kill(value.pid, 0) == 0, abs(Date().timeIntervalSince1970 - value.timestamp) < 2 else { return nil }
        return value
    }
    public func installedVersion() -> String? { (try? read(Receipt.self, "receipt.json"))?.manifest.version }
    public func inspect(_ source: URL) throws -> PointerManifest {
        try regular(source.appendingPathComponent("manifest.json"))
        try regular(source.appendingPathComponent("module.lua"))
        let manifest = try JSONDecoder().decode(PointerManifest.self, from: Data(contentsOf: source.appendingPathComponent("manifest.json")))
        guard manifest.format == 2, manifest.identifier == Self.identifier,
              manifest.version.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil, manifest.sha256 == (try hash(source.appendingPathComponent("module.lua"))) else {
            throw PointerModuleError.unsafe("Unsupported module package or checksum mismatch.")
        }
        guard let digest = manifest.inputsSHA256, digest == (try hash(source.appendingPathComponent("inputs.json"))) else {
            throw PointerModuleError.unsafe("Module input description is missing or changed.")
        }
        _ = try inputGroups(at: source.appendingPathComponent("inputs.json"))
        return manifest
    }
    public func install(from source: URL) throws {
        try install(from: source, cancelling: nil)
    }

    private func install(from source: URL, cancelling: (() -> Bool)?) throws {
        let manifest = try inspect(source)
        let payload = try Data(contentsOf: source.appendingPathComponent("module.lua"))
        guard SHA256.hash(data: payload).map({ String(format: "%02x", $0) }).joined() == manifest.sha256 else {
            throw PointerModuleError.unsafe("Package changed during inspection. Nothing was installed.")
        }
        try locked(cancelling: cancelling) {
            let old = installed
            let receipt: Receipt
            var config = PointerConfiguration()
            if old {
                receipt = try validateOwnedFiles()
                config = try configuration()
                try stopForRemoval()
            } else {
                guard !fm.fileExists(atPath: directory.path) else { throw PointerModuleError.unsafe("Unmanaged module directory already exists; nothing was overwritten.") }
                if fm.fileExists(atPath: initFile.path) { try regular(initFile) }
                let text = fm.fileExists(atPath: initFile.path) ? try String(contentsOf: initFile, encoding: .utf8) : ""
                guard !text.contains("KEYLINE POINTER MODULE"), !text.contains("KeylinePointer") else { throw PointerModuleError.unsafe("Existing loader needs inspection; nothing was overwritten.") }
                let insertion = (text.isEmpty || text.hasSuffix("\n") ? "" : "\n") + Self.block
                receipt = Receipt(manifest: manifest, insertion: insertion, createdInit: !fm.fileExists(atPath: initFile.path))
            }
            // Updates stay disabled until the new Lua implementation is reloaded.
            config.enabled = false; config.uninstall = false; config.revision = UUID().uuidString
            let stage = root.appendingPathComponent(".keyline-pointer-stage-" + UUID().uuidString)
            defer { try? fm.removeItem(at: stage) }
            try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try payload.write(to: stage.appendingPathComponent("module.lua"), options: .atomic)
            try Data(contentsOf: source.appendingPathComponent("inputs.json")).write(to: stage.appendingPathComponent("inputs.json"), options: .atomic)
            try encode(config, to: stage.appendingPathComponent("config.json"))
            let insertion = receipt.insertion.hasPrefix("\n") ? "\n" + Self.block : Self.block
            try encode(Receipt(manifest: manifest, insertion: insertion, createdInit: receipt.createdInit), to: stage.appendingPathComponent("receipt.json"))
            if old {
                let backup = root.appendingPathComponent(".keyline-pointer-backup-" + UUID().uuidString)
                try fm.moveItem(at: directory, to: backup)
                do { try fm.moveItem(at: stage, to: directory) }
                catch { try fm.moveItem(at: backup, to: directory); throw error }
                let text = try String(contentsOf: initFile, encoding: .utf8)
                do {
                    try Data(text.replacingOccurrences(of: receipt.insertion, with: insertion).utf8).write(to: initFile, options: .atomic)
                } catch {
                    try? fm.removeItem(at: directory); try? fm.moveItem(at: backup, to: directory)
                    throw error
                }
                try fm.removeItem(at: backup)
            } else {
                let previous = fm.fileExists(atPath: initFile.path) ? try Data(contentsOf: initFile) : nil
                try fm.moveItem(at: stage, to: directory)
                do {
                    var text = previous ?? Data(); text.append(Data(receipt.insertion.utf8))
                    try text.write(to: initFile, options: .atomic)
                } catch { try? fm.removeItem(at: directory); throw error }
            }
        }
    }
    /// Copies the same bounded loader used by automatic bootstrap; does not execute it.
    public func loadingCommand() throws -> String {
        let receipt = try validateOwnedFiles()
        guard receipt.manifest.format == 2 else { throw PointerModuleError.unsafe("Update the module before loading it.") }
        return PointerHost.loadingCommand(root: root)
    }

    public func snapshot() -> PointerSnapshot {
        let version = installedVersion() ?? ""
        let config = try? configuration(), live = state()
        let condition: PointerCondition
        if !installed { condition = .absent }
        else if (try? read(Receipt.self, "receipt.json"))?.manifest.format != 2 { condition = .incompatible }
        else if let live, let config {
            if live.controlProtocol != 2 { condition = .incompatible }
            else if live.revision != config.revision || live.version != version { condition = .waiting }
            else if live.stopped { condition = .stopped }
            else if (!config.enabled || live.revoked == true || (config.hostInstance != nil && config.hostInstance != live.instance)),
                    !live.tap && !live.enabled && live.mouse == 0 && live.held == 0 { condition = .disabled }
            else if !live.accessibility { condition = .permission }
            else if live.excluded { condition = .excluded }
            else if live.secureInput { condition = .secureInput }
            else if config.enabled && live.tap && live.enabled { condition = .active }
            else { condition = .stopped }
        } else if !hammerspoonRunning(), config?.enabled == false { condition = .disabled }
        else { condition = .unloaded }
        return PointerSnapshot(installed: installed, version: version, configuration: config, state: live, condition: condition)
    }
    /// Read-only catalog for setup, even when the host/module is absent.
    public func bundledInputGroups(from package: URL) throws -> [PointerInputGroup] {
        _ = try inspect(package)
        return try inputGroups(at: package.appendingPathComponent("inputs.json"))
    }
    public func inputGroups() throws -> [PointerInputGroup] {
        _ = try validateOwnedFiles()
        return try inputGroups(at: directory.appendingPathComponent("inputs.json"))
    }
    private func inputGroups(at url: URL) throws -> [PointerInputGroup] {
        try regular(url)
        let groups = try JSONDecoder().decode([PointerInputGroup].self, from: Data(contentsOf: url))
        let actions: Set<String> = ["up", "down", "left", "right", "primary", "secondary", "scrollUp", "scrollDown"]
        guard Set(groups.map(\.id)) == Set(PointerConfiguration.Signals.allCases), groups.count == 2,
              groups.allSatisfy({ $0.title.utf8.count < 128 && $0.inputs.count == 8
                  && Set($0.inputs.map(\.action)) == actions
                  && Set($0.inputs.map(\.keyCode)).count == 8
                  && $0.inputs.allSatisfy({ $0.keyCode < 256 && $0.label.utf8.count < 128 && $0.display.utf8.count < 128 }) }) else {
            throw PointerModuleError.unsafe("Unsupported input description.")
        }
        return groups
    }
    @discardableResult public func setEnabled(_ enabled: Bool) throws -> PointerSnapshot {
        try locked {
            var config = try configuration(); config.enabled = enabled
            return try apply(config)
        }
    }
    /// Preparing from settings never starts the host or requests permissions.
    public func prepareBundled(package: URL) throws {
        guard hostApplication() != nil else { throw PointerModuleError.unsafe("Hammerspoon is not installed.") }
        _ = try stageBundled(package)
    }

    private func stageBundled(_ package: URL, cancelling: (() -> Bool)? = nil) throws -> PointerManifest {
        let bundled = try inspect(package)
        if !installed || installedVersion() != bundled.version { try install(from: package, cancelling: cancelling) }
        return bundled
    }

    public enum PermissionReturn: Equatable, Sendable {
        case observed(instance: String)
        case confirmed(instance: String)
    }

    /// Stage only on explicit setup, then enable only after the verified host acknowledges.
    /// Permission continuation never installs or attaches to a different host session.
    public func connectBundled(package: URL, permissionReturn: PermissionReturn? = nil,
                               isCancelled: @escaping () -> Bool = { false }) throws -> PointerConnection {
        func checkCancellation() throws { if isCancelled() { throw CancellationError() } }
        try checkCancellation()
        guard let host = hostApplication() else { throw PointerModuleError.unsafe("Hammerspoon is not installed.") }
        let bundled = try permissionReturn == nil ? stageBundled(package, cancelling: isCancelled) : inspect(package)
        return try locked(cancelling: isCancelled) {
            try checkCancellation()
            let receipt = try validateOwnedFiles()
            guard receipt.manifest.sha256 == bundled.sha256,
                  receipt.manifest.inputsSHA256 == bundled.inputsSHA256 else {
                throw PointerModuleError.unsafe("The installed module does not match this Keyline build.")
            }
            func live(excluding old: String? = nil, oldPID: pid_t? = nil) throws -> PointerState? {
                let config = try configuration()
                guard let state = state(), state.pid != oldPID, state.controlProtocol == 2, state.version == bundled.version,
                      state.revision == config.revision, !state.stopped,
                      let instance = state.instance, !instance.isEmpty, instance != old,
                      matchesHost(state.pid, host) else { return nil }
                return state
            }
            func awaitLoad(excluding old: String? = nil, oldPID: pid_t? = nil, seconds: TimeInterval) throws -> PointerState? {
                let deadline = ProcessInfo.processInfo.systemUptime + seconds
                repeat {
                    try checkCancellation()
                    if let state = try live(excluding: old, oldPID: oldPID) { return state }
                    Thread.sleep(forTimeInterval: 0.025)
                } while ProcessInfo.processInfo.systemUptime < deadline
                return nil
            }
            let timedOut = PointerModuleError.unsafe("Hammerspoon did not acknowledge loading the Keyline module. Try again.")
            var current = try live()
            if let permissionReturn {
                let instance: String
                switch permissionReturn {
                case .observed(let value), .confirmed(let value): instance = value
                }
                guard let state = current, state.instance == instance else { throw PointerHost.LoadError.hostChanged }
                if !state.accessibility, case .confirmed = permissionReturn {
                    try checkCancellation()
                    try reopenRuntime(host, state.pid, isCancelled)
                    current = try awaitLoad(excluding: instance, oldPID: state.pid, seconds: acknowledgementTimeout)
                }
            } else if current == nil {
                do {
                    try loadRuntime(root)
                    current = try awaitLoad(seconds: acknowledgementTimeout)
                } catch PointerHost.LoadError.noCommandChannel(let pid) {
                    current = try awaitLoad(seconds: min(0.35, acknowledgementTimeout))
                    if current == nil {
                        let old = state()?.instance
                        try checkCancellation()
                        try reopenRuntime(host, pid, isCancelled)
                        current = try awaitLoad(excluding: old, oldPID: pid, seconds: acknowledgementTimeout)
                    }
                }
            }
            guard let state = current, let instance = state.instance else { throw timedOut }
            try checkCancellation()
            guard state.accessibility else { return .awaitingPermission(instance: instance) }
            var config = try configuration()
            let stored: PointerConfiguration = try read(PointerConfiguration.self, "config.json")
            let identityNeedsPublication = stored.excludedApplications != config.excludedApplications
            if !identityNeedsPublication, config.enabled, config.hostInstance == instance, state.revoked != true,
               state.excluded || state.secureInput || (state.enabled && state.tap) { return .enabled }
            config.hostInstance = instance
            config.hostBundlePath = host.path
            config.enabled = true
            _ = try apply(config, isCancelled: isCancelled, matchingHost: (state.pid, host))
            return .enabled
        }
    }

    /// A new host session cannot reuse this enable. Settings complete first-use
    /// setup explicitly; other clients may opt in to the bounded bootstrap path.
    public func setBundledEnabled(_ enabled: Bool, package: URL, allowBootstrap: Bool = true) throws {
        guard enabled else { _ = try setEnabled(false); return }
        guard let host = hostApplication() else {
            throw PointerModuleError.unsafe("Hammerspoon is not installed.")
        }
        let bundled = try stageBundled(package)
        try locked {
            let receipt = try validateOwnedFiles()
            guard receipt.manifest.sha256 == bundled.sha256,
                  receipt.manifest.inputsSHA256 == bundled.inputsSHA256 else {
                throw PointerModuleError.unsafe("The installed module does not match this Keyline build.")
            }
            func currentHost() -> String? {
                guard let state = state(), state.controlProtocol == 2, state.version == bundled.version,
                      !state.stopped, let instance = state.instance, !instance.isEmpty else { return nil }
                return instance
            }
            if !allowBootstrap {
                guard currentHost() != nil else {
                    throw PointerModuleError.unsafe("Load the Keyline module in Hammerspoon before enabling mouse control.")
                }
                guard state()?.accessibility == true else {
                    throw PointerModuleError.unsafe("Allow Accessibility access for Hammerspoon before enabling mouse control.")
                }
            }
            // A running host may already be loading the managed init block while
            // the optional command channel fails. Only the host state can decide.
            var loadingError: Error?
            if allowBootstrap && currentHost() == nil {
                do { try loadRuntime(root) } catch { loadingError = error }
            }
            let deadline = Date().addingTimeInterval(acknowledgementTimeout)
            repeat {
                if let instance = currentHost() {
                    var config = try configuration()
                    config.hostInstance = instance
                    config.hostBundlePath = host.path
                    config.enabled = true
                    _ = try apply(config)
                    return
                }
                Thread.sleep(forTimeInterval: 0.025)
            } while Date() < deadline
            if let loadingError { throw loadingError }
            throw PointerModuleError.unsafe("Hammerspoon did not load the Keyline module.")
        }
    }

    @discardableResult public func setSpeed(_ speed: Double) throws -> PointerSnapshot {
        try modify { $0.speed = speed }
    }
    @discardableResult public func setSignals(_ signals: PointerConfiguration.Signals) throws -> PointerSnapshot {
        try modify { $0.signals = signals }
    }
    @discardableResult public func setExcludedApplications(_ applications: [String]) throws -> PointerSnapshot {
        try modify { $0.excludedApplications = applications }
    }
    private func modify(_ change: (inout PointerConfiguration) -> Void) throws -> PointerSnapshot {
        try locked {
            var config = try configuration(); change(&config)
            return try apply(config)
        }
    }
    @discardableResult public func configure(_ value: PointerConfiguration) throws -> PointerSnapshot {
        try locked { try apply(value) }
    }
    private func apply(_ value: PointerConfiguration, isCancelled: () -> Bool = { false },
                       matchingHost: (pid: pid_t, url: URL)? = nil) throws -> PointerSnapshot {
        let receipt = try validateOwnedFiles()
        guard receipt.manifest.format == 2 else { throw PointerModuleError.unsafe("Update the module before enabling it.") }
        guard value.speed.isFinite, (100...1500).contains(value.speed), value.excludedApplications.count <= 100,
              value.excludedApplications.allSatisfy({ !$0.isEmpty && $0.utf8.count < 256
                  && $0.range(of: #"^[A-Za-z0-9][A-Za-z0-9.-]*$"#, options: .regularExpression) != nil }) else {
            throw PointerModuleError.unsafe("Invalid speed or excluded application identifier.")
        }
        var config = value
        config.excludedApplications = PointerIdentityCompatibility.exclusions(config.excludedApplications)
        config.revision = UUID().uuidString; config.uninstall = false
        if config.enabled, let instance = config.hostInstance, state()?.instance != instance {
            throw PointerModuleError.unsafe("The Hammerspoon session changed. Enable mouse control again.")
        }
        if !config.enabled { config.hostInstance = nil; config.hostBundlePath = nil }
        if isCancelled() { throw CancellationError() }
        if let matchingHost {
            guard let live = state(), live.pid == matchingHost.pid, matchesHost(live.pid, matchingHost.url),
                  live.instance == config.hostInstance, live.accessibility, !live.stopped else {
                throw PointerModuleError.unsafe("The authorized host changed. Try again.")
            }
        }
        try encode(config, to: directory.appendingPathComponent("config.json"))
        do {
            if !config.enabled && !hammerspoonRunning() { return snapshot() }
            if config.enabled && matchingHost == nil && (state()?.controlProtocol != 2 || state()?.stopped != false) { try loadRuntime(root) }
            let deadline = ProcessInfo.processInfo.systemUptime + acknowledgementTimeout
            repeat {
                if isCancelled() { throw CancellationError() }
                let current = snapshot()
                if let live = current.state, live.revision == config.revision, live.version == receipt.manifest.version,
                   (config.hostInstance == nil || live.instance == config.hostInstance),
                   live.revoked != true,
                   (matchingHost.map { live.pid == $0.pid && matchesHost(live.pid, $0.url) && live.accessibility } ?? true),
                   live.controlProtocol == 2, live.instance?.isEmpty == false, !live.stopped {
                    if config.enabled && [.active, .permission, .secureInput, .excluded].contains(current.condition) { return current }
                    if !config.enabled && current.condition == .disabled { return current }
                }
                Thread.sleep(forTimeInterval: 0.025)
            } while ProcessInfo.processInfo.systemUptime < deadline
            throw PointerModuleError.unsafe("The module did not acknowledge this operation. Conversion is not confirmed.")
        } catch {
            // Serialized across all clients: revoke this exact request, never leave a latent enable.
            if config.enabled, (try? configuration())?.revision == config.revision {
                config.enabled = false; config.revision = UUID().uuidString
                try encode(config, to: directory.appendingPathComponent("config.json"))
            }
            throw error
        }
    }
    public func uninstall() throws {
        try locked {
            guard installed else { return }
            let receipt = try validateOwnedFiles()
            try stopForRemoval()
            // Recheck ownership after waiting for the live module to acknowledge.
            _ = try validateOwnedFiles()
            let text = try String(contentsOf: initFile, encoding: .utf8)
            let remainder = text.replacingOccurrences(of: receipt.insertion, with: "")
            try Data(remainder.utf8).write(to: initFile, options: .atomic)
            do { try fm.removeItem(at: directory) }
            catch { try? Data(text.utf8).write(to: initFile, options: .atomic); throw error }
            if receipt.createdInit && remainder.isEmpty { try fm.removeItem(at: initFile) }
        }
    }
    private func stopForRemoval() throws {
        if !hammerspoonRunning() { return }
        var config = try configuration()
        let last = try? read(PointerState.self, "state.json")
        let alreadyStopped = last.map { $0.stopped && $0.version == installedVersion() && !$0.enabled
            && !$0.tap && $0.held == 0 && $0.mouse == 0 } ?? false
        guard alreadyStopped || state() != nil else { throw PointerModuleError.notStopped }
        config.enabled = false; config.uninstall = true; config.revision = UUID().uuidString
        try encode(config, to: directory.appendingPathComponent("config.json"))
        if alreadyStopped { return }
        let deadline = Date().addingTimeInterval(4)
        repeat {
            if let state = state(), state.revision == config.revision, !state.enabled, !state.tap,
               state.held == 0, state.mouse == 0, state.stopped { return }
            if !hammerspoonRunning() { return }
            Thread.sleep(forTimeInterval: 0.05)
        } while Date() < deadline
        throw PointerModuleError.notStopped
    }
    private func validateOwnedFiles() throws -> Receipt {
        guard installed else { throw PointerModuleError.notInstalled }
        try regular(directory, directory: true)
        for name in ["module.lua", "config.json", "receipt.json"] { try regular(directory.appendingPathComponent(name)) }
        if fm.fileExists(atPath: directory.appendingPathComponent("state.json").path) { try regular(directory.appendingPathComponent("state.json")) }
        let receipt = try read(Receipt.self, "receipt.json")
        let names = Set(try fm.contentsOfDirectory(atPath: directory.path))
        for name in names {
            do { try regular(directory.appendingPathComponent(name)) }
            catch {
                let issue = error as NSError
                let vanishedTemporary = name.hasSuffix(".tmp") && issue.domain == NSCocoaErrorDomain
                    && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(issue.code)
                if !vanishedTemporary { throw error }
            }
        }
        var ownedNames: Set<String> = ["module.lua", "config.json", "receipt.json", "state.json", "state.json.tmp", "config.json.tmp"]
        if receipt.manifest.format == 2 { ownedNames.insert("inputs.json") }
        guard names.isSubset(of: ownedNames),
              receipt.manifest.identifier == Self.identifier, [1, 2].contains(receipt.manifest.format),
              receipt.manifest.sha256 == (try hash(directory.appendingPathComponent("module.lua"))) else {
            throw PointerModuleError.unsafe("Module files were modified or contain unowned files. Nothing was deleted.")
        }
        if receipt.manifest.format == 2 {
            guard receipt.manifest.inputsSHA256 == (try hash(directory.appendingPathComponent("inputs.json"))) else {
                throw PointerModuleError.unsafe("Input description was modified. Nothing was deleted.")
            }
        }
        try regular(initFile)
        let text = try String(contentsOf: initFile, encoding: .utf8)
        guard !receipt.insertion.isEmpty,
              [Self.block, "\n" + Self.block, Self.oldBlock, "\n" + Self.oldBlock].contains(receipt.insertion),
              text.components(separatedBy: receipt.insertion).count == 2,
              text.components(separatedBy: "-- BEGIN KEYLINE POINTER MODULE v1").count == 2 else {
            throw PointerModuleError.unsafe("Module loader was modified. Nothing was deleted; preserve your init.lua and inspect its module block.")
        }
        return receipt
    }
    private func regular(_ url: URL, directory: Bool = false) throws {
        let info = try fm.attributesOfItem(atPath: url.path)
        guard info[.type] as? FileAttributeType == (directory ? .typeDirectory : .typeRegular),
              directory || ((info[.size] as? NSNumber)?.intValue ?? Int.max) < 1_048_576 else {
            throw PointerModuleError.unsafe("Unsafe module path (symlink, unexpected type, or oversized file): " + url.path)
        }
    }
    private func read<T: Decodable>(_ type: T.Type, _ name: String) throws -> T {
        let url = directory.appendingPathComponent(name)
        try regular(url)
        return try JSONDecoder().decode(type, from: Data(contentsOf: url))
    }
    private func hash(_ url: URL) throws -> String { SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined() }
    private func encode<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(value).write(to: url, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    private func locked<T>(cancelling: (() -> Bool)? = nil, _ body: () throws -> T) throws -> T {
        if !fm.fileExists(atPath: root.path) { try fm.createDirectory(at: root, withIntermediateDirectories: true) }
        try regular(root, directory: true)
        // Cross-process lock: the independent CLI and hosted UI share this file.
        let deadline = ProcessInfo.processInfo.systemUptime + acknowledgementTimeout
        func checkWaiting() throws {
            if cancelling?() == true { throw CancellationError() }
            if ProcessInfo.processInfo.systemUptime >= deadline {
                throw PointerModuleError.unsafe("Another module operation is in progress. Try again.")
            }
            Thread.sleep(forTimeInterval: 0.025)
        }
        if cancelling == nil { Self.operationLock.lock() }
        else { while !Self.operationLock.try() { try checkWaiting() } }
        defer { Self.operationLock.unlock() }
        let key = SHA256.hash(data: Data(root.path.utf8)).map { String(format: "%02x", $0) }.joined()
        let url = fm.temporaryDirectory.appendingPathComponent("keyline-pointer-" + key + ".lock")
        let descriptor = Darwin.open(url.path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw PointerModuleError.unsafe("Cannot lock the module directory.") }
        defer { close(descriptor) }
        var lock = flock(); lock.l_type = Int16(F_WRLCK); lock.l_whence = Int16(SEEK_SET)
        if cancelling == nil {
            guard fcntl(descriptor, F_SETLKW, &lock) != -1 else {
                throw PointerModuleError.unsafe("Another module operation is in progress.")
            }
        } else {
            while fcntl(descriptor, F_SETLK, &lock) == -1 {
                guard errno == EAGAIN || errno == EACCES || errno == EINTR else {
                    throw PointerModuleError.unsafe("Cannot lock the module directory.")
                }
                try checkWaiting()
            }
        }
        defer { lock.l_type = Int16(F_UNLCK); _ = fcntl(descriptor, F_SETLK, &lock) }
        if cancelling?() == true { throw CancellationError() }
        return try body()
    }
}
